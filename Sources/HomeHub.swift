import SwiftUI
import AppKit

@MainActor struct HomeHub: View {
  let hardware: () -> Void
  @ObservedObject private var prefs = DashboardPreferences.shared
  @Environment(\.controlActiveState) private var active
  @State private var week = false
  @ObservedObject private var local = LocalModelUsage.shared
  @State private var sessionLines = [String]()
  @State private var readings = [String]()
  @State private var query = ""
  @FocusState private var focused: Bool
  @State private var now = Date()
  @State private var git: GitActivityCounts?
  @State private var activityEnd = Date()
  @State private var machine = "Reading local history…"
  @State private var meanCPU: Double?
  @State private var revision = UUID()
  private var names: [String] { prefs.layout.sections }
  private var hidden: Set<String> { prefs.layout.hiddenHome ?? [] }
  private static func start(_ date: Date, week: Bool, calendar: Calendar = .current) -> Date {
    let midnight = calendar.startOfDay(for: date)
    guard week else { return midnight }
    let offset = (calendar.component(.weekday, from: midnight) + 5) % 7
    let monday = calendar.date(byAdding: .day, value: -offset, to: midnight) ?? midnight
    return calendar.startOfDay(for: monday)
  }
  private var from: Date { Self.start(now, week: week) }
  private static func words(_ query: String) -> [Substring] {
    query.lowercased().split { !$0.isLetter && !$0.isNumber }
  }

  private static func period(for query: String) -> Bool? {
    let terms = words(query)
    guard !terms.contains("last"), !terms.contains("previous"),
          !terms.contains("next"), !terms.contains("yesterday") else { return nil }
    return terms.last { $0 == "week" || $0 == "today" }.map { $0 == "week" }
  }

  private static func matches(_ text: String, _ query: String) -> Bool {
    let terms = words(query).filter {
      !["how", "much", "many", "what", "did", "do", "i", "my", "have", "me", "show", "the",
        "this", "is", "are", "today", "week", "were", "used", "use", "was", "of", "in", "on"].contains($0)
    }
    return terms.allSatisfy { text.localizedStandardContains(String($0)) }
  }
  private func readSessions() {
    guard !hidden.contains("AI sessions") else { sessionLines = []; return }
    let end = Date()
    var lines = UsageMetadata.overview(from: from, to: end).map(Self.usage)
    if let gemini = GeminiSessions.summary(from: from, to: end) { lines.append(gemini) }
    sessionLines = lines
  }
  private func readLimits() {
    readings = hidden.contains("Limits now") ? [] : QuotaDashboard.homeReadings(at: Date())
  }

  private func refresh() {
    now = Date()
    activityEnd = now
    readLimits()
    git = nil
    meanCPU = nil
    machine = "Reading local history…"
    revision = UUID()
  }

  private func load() async {
    let token = revision, start = from, end = now
    async let cpu: Void = readMachine(start, end, token, retry: true)
    if !hidden.contains("Git activity") {
      let counts = await GitActivity.counts(from: start, to: end)
      if token == revision && !Task.isCancelled { git = counts }
    }
    await cpu
  }
  private func readMachine(_ start: Date, _ end: Date, _ token: UUID, retry: Bool) async {
    guard !hidden.contains("This Mac") else { return }
    let result = await Task.detached(priority: .utility) {
      try? History.shared.cpuSummary(from: Int(start.timeIntervalSince1970),
        through: Int(end.timeIntervalSince1970))
    }.value
    guard token == revision, !Task.isCancelled else { return }
    guard let result else { machine = "History unavailable · see Diagnostics"; return }
    meanCPU = result.mean
    if result.mean != nil {
      if result.samples == 1 { machine = "1 CPU reading"; return }
      machine = "\(result.measured.formatted()) of \(result.samples.formatted()) samples with CPU data"
    } else if retry {
      machine = "Waiting for a CPU sample…"
      try? await Task.sleep(for: .seconds(4))
      guard token == revision, !Task.isCancelled else { return }
      await readMachine(start, Date(), token, retry: false)
    } else { machine = "No CPU readings in this period" }
  }

  private var commits: String {
    guard let git else { return "Checking selected folders…" }
    if git.unavailable > git.repositories { return "Git selection unavailable · review folders" }
    if git.repositories == 0 { return "Choose local repositories" }
    if git.unavailable == git.repositories { return "Selected repositories unavailable" }
    let selected = git.repositories == 1 ? "1 repository" : "\(git.repositories) repositories"
    return selected + (git.complete ? "" : " · \(git.unavailable) unavailable")
  }
  private static func usage(_ value: UsageMetadataSummary) -> String {
    if let status = value.status { return value.provider + " · " + status }
    guard value.updated != nil else { return value.provider + " · Waiting for a scan" }
    var line = value.provider + " · "
    if value.events == 0 { line += "No matching events" }
    else {
      if value.sessions == 0 { line += "Session count unavailable" }
      else if value.unidentifiedEvents > 0 {
        line += value.sessions == 1 ? "1 identified session" : "\(value.sessions.formatted()) identified sessions"
      } else { line += value.sessions == 1 ? "1 session" : "\(value.sessions.formatted()) sessions" }
      if value.incomplete < value.events { line += " · \(value.tokens.formatted()) tokens" }
      if let price = value.estimate {
        line += " · " + price.formatted(.currency(code: "USD")) + " est. (\(value.priced)/\(value.events))"
      }
    }
    if value.partial || value.incomplete > 0 { line += " · Partial" }
    return line
  }

  private struct Tile: Identifiable {
    let id: String, icon: String, keywords: String
    var value: String? = nil
    let detail: String, open: () -> Void
  }
  private static func duration(_ seconds: Int) -> String {
    if seconds >= 3600 { return "\(seconds / 3600) hr \(seconds / 60 % 60) min" }
    if seconds >= 60 { return "\(seconds / 60) min \(seconds % 60) sec" }
    return "\(seconds) sec"
  }

  private static func commitValue(_ counts: GitActivityCounts?) -> String? {
    guard let counts, counts.repositories > counts.unavailable else { return nil }
    let count = counts.total == 1 ? "1 commit" : "\(counts.total.formatted()) commits"
    return counts.complete ? count : count + " · Partial"
  }

  private static func sourceMessage(_ status: String, setup: String, empty: String) -> String {
    switch status {
    case "Off", "Not started": return setup
    case "Last check added time", "Last check added no time": return empty
    default: return status.hasPrefix("Checked") ? empty : status
    }
  }

  private static func workflowDetail(_ runs: WorkflowCoverage) -> String {
    var detail = runs.dated == 0 ? "No confirmed runs in this period" : "\(runs.unknown) unknown"
    if runs.rejected > 0 { detail += " · \(runs.rejected) rejected across the folder (date unknown)" }
    return detail
  }

  private var visible: [String] { names.filter { !hidden.contains($0) } }

  private var searchPrompt: String {
    let example: String
    switch visible.first {
    case "AI sessions": example = "tokens today"
    case "Limits now": example = "quota"
    case "Git activity": example = "commits this week"
    case "This Mac": example = "CPU"
    case "App activity": example = "app time"
    case "Workflow results": example = "tests"
    default: return "Search local summaries"
    }
    return "Search local summaries, e.g. " + example
  }

  private var tiles: [Tile] {
    var sessions = sessionLines
    if !hidden.contains("AI sessions"), let counts = local.totals(from: from, to: Date()) {
      sessions.append("Local model this run · " + counts)
    }
    let openGemini = Self.words(query).contains("gemini")
    let quotas = readings
    let time = hidden.contains("App activity") ? nil : AppActivity.summary(from: from, to: activityEnd)
    let runs = hidden.contains("Workflow results") ? nil : WorkflowResults.coverage(from: from, to: activityEnd)
    let outcomes = runs.map(Self.workflowDetail)
    let appStatus = hidden.contains("App activity") ? "" : AppActivity.healthSummary()
    let workflowStatus = hidden.contains("Workflow results") ? "" : WorkflowResults.healthSummary()
    let apps = time.map {
      let label = $0.apps == 1 ? "1 app recorded" : "\($0.apps) apps recorded"
      return appStatus.hasPrefix("Last check") ? label : label + " · " + appStatus
    }
    let all = [
      Tile(id: "AI sessions", icon: "text.bubble",
           keywords: "Claude Codex Antigravity Gemini CLI local models usage tokens costs spend prices projects dollars",
           detail: sessions.isEmpty ? "Choose local session folders" : sessions.joined(separator: "\n"),
           open: {
             if openGemini { GeminiSessions.show() } else { UsageMetadata.show() }
           }),
      Tile(id: "Limits now", icon: "gauge.with.dots.needle.50percent",
           keywords: "Claude Codex Antigravity Gemini Duet AI usage quota remaining allowance reset pill",
           detail: quotas.isEmpty ? "No current readings · View AI usage" : quotas.joined(separator: "\n"),
           open: { QuotaDashboard.show() }),
      Tile(id: "Git activity", icon: "arrow.triangle.branch",
           keywords: "commits repositories code projects", value: Self.commitValue(git),
           detail: commits, open: { GitActivity.show() }),
      Tile(id: "This Mac", icon: "desktopcomputer", keywords: "hardware performance CPU average",
           value: meanCPU.map { String(format: "%.1f%% mean CPU", $0) }, detail: machine, open: hardware),
      Tile(id: "App activity", icon: "macwindow.on.rectangle", keywords: "applications apps usage foreground active time allocation spend",
           value: time.map { Self.duration($0.seconds) + " estimated" },
           detail: apps ?? Self.sourceMessage(appStatus,
             setup: "Choose apps to track time", empty: "No time recorded in this period"),
           open: { AppActivity.show() }),
      Tile(id: "Workflow results", icon: "checklist", keywords: "builds tests automations jobs passed failed unknown",
           value: runs.flatMap { $0.dated > 0 ? "\($0.passed) passed · \($0.failed) failed" : nil },
           detail: outcomes ?? Self.sourceMessage(workflowStatus,
             setup: "Choose a results folder", empty: "No confirmed runs in this period"),
           open: { WorkflowResults.show() }),
    ]
    return visible.compactMap { id in all.first { $0.id == id } }
      .filter { Self.matches([$0.id, $0.keywords, $0.value ?? "", $0.detail].joined(separator: " "), query) }
  }

  private var customize: some View {
    Menu {
      ForEach(names, id: \.self) { name in
        Toggle(name, isOn: Binding(get: { !hidden.contains(name) }, set: { show in
          var changed = hidden
          if show { changed.remove(name) } else { changed.insert(name) }
          prefs.change { $0.hiddenHome = changed }
        })).disabled(!hidden.contains(name) && visible.count == 1)
      }
      Divider()
      Menu("Move to first position") {
        ForEach(visible, id: \.self) { name in
          Button(name) { prefs.change { $0.first(name) } }
        }
      }
      Toggle("Single column", isOn: Binding(get: { prefs.layout.homeList == true },
        set: { enabled in prefs.change { $0.homeList = enabled } }))
      Button("Show all") { prefs.change { $0.hiddenHome = nil } }
      Button("Restore Home layout") {
        prefs.change { $0.hiddenHome = nil; $0.homeList = nil; $0.homeOrder = nil }
      }
    } label: { Label("Widgets", systemImage: "square.grid.2x2") }.fixedSize()
  }

  var body: some View {
    let matches = tiles
    let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(week ? "This week" : "Today").font(.title.bold()).accessibilityAddTraits(.isHeader)
          Text("Since \(from.formatted(date: .abbreviated, time: .shortened)) · Local time")
            .font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Picker("Overview period", selection: $week) {
          Text("Today").tag(false)
          Text("This week").tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 172)
        customize
        Button(action: refresh) { Label("Refresh overview", systemImage: "arrow.clockwise") }
          .labelStyle(.iconOnly).keyboardShortcut("r")
      }
      HStack {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(searchPrompt, text: $query)
          .textFieldStyle(.plain).focused($focused)
          .accessibilityLabel("Search visible summaries on this Mac")
          .onSubmit { if searching && matches.count == 1 { matches.first?.open() } }
          .onExitCommand {
            if query.isEmpty { focused = false } else { query = "" }
          }
        if !query.isEmpty {
          Button { query = ""; focused = true } label: { Image(systemName: "xmark.circle.fill") }
            .accessibilityLabel("Clear search").buttonStyle(.plain)
        }
        if searching {
          Text(matches.count == 1 ? "1 match · Return to open" : "\(matches.count) matches")
            .font(.callout).foregroundStyle(.secondary).fixedSize()
        }
        Group {
          Button("⌘K") { focused = true }.buttonStyle(.plain).keyboardShortcut("k")
            .accessibilityLabel("Search summaries")
        }
      }.padding(10).background(.background, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(focused ? Color.accentColor : .primary.opacity(0.18)))
      if let issue = prefs.issue { Text(issue).foregroundStyle(.orange) }
      if matches.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text("No matching widgets").font(.headline)
          Text("Search only includes visible summaries for today or this week. Adjust Widgets to show more.")
            .foregroundStyle(.secondary)
          Button("Clear search") { query = ""; focused = true }
        }.padding(.vertical, 8)
      }
      LazyVGrid(columns: [GridItem(prefs.layout.homeList == true || matches.count == 1 ? .flexible() : .adaptive(minimum: 280),
        spacing: 12, alignment: .top)], spacing: 12) {
        ForEach(matches) { item in
          Button(action: item.open) {
            VStack(alignment: .leading, spacing: 10) {
              HStack {
                Image(systemName: item.icon).foregroundStyle(Color.accentColor)
                Text(item.id).font(.headline)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
              }
              if let value = item.value {
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().multilineTextAlignment(.leading)
              }
              Text(item.detail).monospacedDigit().foregroundStyle(Color.primary.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            }.padding(16).frame(maxWidth: .infinity, minHeight: 90, maxHeight: .infinity, alignment: .topLeading)
              .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
              .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.primary.opacity(0.09)))
              .contentShape(Rectangle())
          }.buttonStyle(.plain)
            .accessibilityLabel([item.id, item.value, item.detail].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Open details")
            .help(item.id == "AI sessions" ? "Right-click for Gemini CLI and session folders" :
              "Open \(item.id). Right-click for widget options.")
            .contextMenu {
              if item.id != visible.first {
                Button("Move to first position") { prefs.change { $0.first(item.id) } }
              }
              Button("Hide \(item.id)") {
                prefs.change { $0.hiddenHome = hidden.union([item.id]) }
              }.disabled(visible.count == 1)
              if item.id == "AI sessions" {
                Divider()
                Button("Session folders…") { UsageMetadata.show() }
                Button("Gemini CLI…") { GeminiSessions.show() }
              }
            }
        }
      }
      Divider()
      HStack {
        Button("Connect AI tools…") { Dashboard.openConnections() }
        Button("Automatic checks…") { BackgroundCollection.shared.show() }
        Button("Floating pill…") { QuotaDashboard.showPillSettings() }
        Spacer()
        Button("Profiles…") { ProfilePicker.show() }
      }
    }
    .frame(maxWidth: 1130, alignment: .leading)
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalSessionsChanged"))) { _ in
      readSessions()
    }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalActivityChanged"))) { _ in
      activityEnd = Date()
    }
    .onAppear { readLimits() }
    .onReceive(NotificationCenter.default.publisher(for: QuotaDashboard.readingsChanged)) { _ in
      readLimits()
    }
    .task(id: revision) { readSessions(); await load() }
    .onChange(of: query) { _, next in
      if let selection = Self.period(for: next) { week = selection }
    }
    .onChange(of: week) { refresh() }
    .onChange(of: hidden) { refresh() }
    .onChange(of: active) { if active != .inactive { refresh() } }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalHardwareWipeFinished"))) { _ in refresh() }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalHardwareImported"))) { _ in refresh() }
    .onReceive(NotificationCenter.default.publisher(for: Notification.Name("opsLocalGitSelectionChanged"))) { _ in refresh() }
    .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
      if active != .inactive { refresh() }
    }
  }
  #if OPS_TEST
  static func test() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let sunday = cal.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 14))!
    precondition(cal.component(.day, from: start(sunday, week: true, calendar: cal)) == 2)
    precondition(cal.component(.hour, from: start(sunday, week: false, calendar: cal)) == 0)
    cal.timeZone = TimeZone(identifier: "America/Santiago")!
    let gap = cal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12))!
    precondition(cal.component(.hour, from: start(gap, week: false, calendar: cal)) == 1)
    precondition(cal.component(.hour, from: start(gap, week: true, calendar: cal)) == 0)
    var missing = UsageMetadataSummary(provider: "Test", events: 2, unidentifiedEvents: 1, updated: gap)
    precondition(usage(missing).contains("Session count unavailable"))
    missing.sessions = 1
    precondition(usage(missing).contains("1 identified session"))
    for status in ["Scan stale", "Scanning", "Unreadable records"] {
      missing.status = status
      precondition(usage(missing) == "Test · " + status)
    }
    let damaged = WorkflowCoverage(passed: 1, failed: 0, unknown: 1, rejected: 2)
    precondition(workflowDetail(damaged).contains("1 unknown · 2 rejected"))
    precondition(matches("Git commits", "How many commits today?"))
    precondition(!matches("Git commits", "tokens"))
    precondition(matches("Mac CPU", "How much CPU did my Mac use today?"))
    precondition(matches("apps time spend", "How much time did I spend in apps this week?"))
    precondition(period(for: "How many commits THIS WEEK?") == true)
    precondition(period(for: "today") == false && period(for: "last week") == nil)
    precondition(period(for: "weekly") == nil && period(for: "") == nil)
    precondition(duration(7) == "7 sec" && duration(3665) == "1 hr 1 min")
    precondition(commitValue(.init(repositories: 1, unavailable: 1, perMinute: [:])) == nil)
    precondition(commitValue(.init(repositories: 1, unavailable: 0, perMinute: [:])) == "0 commits")
    precondition(commitValue(.init(repositories: 2, unavailable: 1, perMinute: [1: 1])) == "1 commit · Partial")
    precondition(sourceMessage("Paused", setup: "Set up", empty: "Empty") == "Paused")
    print("Home calendar, local search, durations and partial summaries passed.")
  }
  #endif
}
