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
  @State private var revision = UUID()
  private var names: [String] { prefs.layout.sections }
  private var hidden: Set<String> { prefs.layout.hiddenHome ?? [] }
  private static func start(_ date: Date, week: Bool, calendar: Calendar = .current) -> Date {
    let midnight = calendar.startOfDay(for: date)
    guard week else { return midnight }
    let offset = (calendar.component(.weekday, from: midnight) + 5) % 7
    return calendar.date(byAdding: .day, value: -offset, to: midnight) ?? midnight
  }
  private var from: Date { Self.start(now, week: week) }
  private static func matches(_ text: String, _ query: String) -> Bool {
    let terms = query.lowercased().split { !$0.isLetter && !$0.isNumber }
      .filter { !["how","much","many","what","did","do","i","my","have","me","show","the","this","is","are","today","week","were","used","of","in","on"].contains($0) }
    return terms.allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
  }
  private func readSessions() {
    sessionLines = hidden.contains("AI sessions") ? [] :
      UsageMetadata.overview(from: from, to: Date()).map(usage)
  }
  private func refresh() {
    now = Date()
    activityEnd = now
    git = nil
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
    if let mean = result.mean {
      machine = String(format: "%.1f%% mean CPU · %d of %d samples", mean, result.measured, result.samples)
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
    return "\(git.total) commits · \(git.repositories) selected" +
      (git.complete ? "" : " · \(git.unavailable) unavailable")
  }
  private func usage(_ value: UsageMetadataSummary) -> String {
    guard value.updated != nil else { return value.provider + " · " + (value.status ?? "Waiting for a scan") }
    var line = value.provider + " · "
    if value.events == 0 { line += "No matching events" }
    else {
      line += "\(value.sessions) sessions"
      if value.incomplete < value.events { line += " · \(value.tokens.formatted()) tokens" }
      if let price = value.estimate {
        line += " · " + price.formatted(.currency(code: "USD")) + " est. (\(value.priced)/\(value.events))"
      }
    }
    if value.partial || value.incomplete > 0 { line += " · Partial" }
    return line
  }

  private struct Tile: Identifiable {
    let id: String, icon: String, keywords: String, detail: String, open: () -> Void
  }
  private var tiles: [Tile] {
    var sessions = sessionLines
    if let counts = local.totals(from: from, to: Date()) {
      sessions.append("Local model this run · " + counts)
    }
    let quotas = readings
    let time = AppActivity.summary(from: from, to: activityEnd)
    let runs = WorkflowResults.summary(from: from, to: activityEnd)
    let outcomes = runs.map { "\($0.passed) passed · \($0.failed) failed · \($0.unknown) unknown" }
    let apps = time.map { "\($0.seconds / 60) min \($0.seconds % 60) sec estimated · \($0.apps) apps" }
    let all = [
      Tile(id: "AI sessions", icon: "text.bubble", keywords: "token tokens models costs spend prices projects dollars",
           detail: sessions.isEmpty ? "Choose Claude Code, Codex or Antigravity folders" : sessions.joined(separator: "\n"), open: { UsageMetadata.show() }),
      Tile(id: "Limits now", icon: "gauge.with.dots.needle.50percent", keywords: "quota quotas remaining allowance reset pill",
           detail: quotas.isEmpty ? "No current readings · view AI usage" : quotas.joined(separator: "\n"), open: { QuotaDashboard.show() }),
      Tile(id: "Git activity", icon: "arrow.triangle.branch", keywords: "commit commits repositories code projects", detail: commits, open: { GitActivity.show() }),
      Tile(id: "This Mac", icon: "desktopcomputer", keywords: "hardware performance cpu average", detail: machine, open: hardware),
      Tile(id: "App activity", icon: "macwindow.on.rectangle", keywords: "application foreground active time allocation",
           detail: apps ?? "No time recorded · choose apps", open: { AppActivity.show() }),
      Tile(id: "Workflow results", icon: "checklist", keywords: "build builds tests automations jobs",
           detail: outcomes ?? "No confirmed runs · check source", open: { WorkflowResults.show() }),
    ]
    return names.compactMap { id in all.first { $0.id == id } }
      .filter { !hidden.contains($0.id) && Self.matches($0.id + " " + $0.keywords + " " + $0.detail, query) }
  }

  private var customize: some View {
    Menu {
      ForEach(names, id: \.self) { name in
        Toggle(name, isOn: Binding(get: { !hidden.contains(name) }, set: { show in
          var changed = hidden
          if show { changed.remove(name) } else { changed.insert(name) }
          prefs.change { $0.hiddenHome = changed }
        })).disabled(!hidden.contains(name) && names.filter { !hidden.contains($0) }.count == 1)
      }
      Divider()
      Menu("Move to first position") {
        ForEach(names.filter { !hidden.contains($0) }, id: \.self) { name in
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
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(week ? "This week" : "Today").font(.title.bold())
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
        TextField("Search local summaries, e.g. How many commits?", text: $query)
          .textFieldStyle(.plain).focused($focused)
          .onSubmit { if matches.count == 1 { matches.first?.open() } }
        if !query.isEmpty {
          Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
            .accessibilityLabel("Clear search").buttonStyle(.plain)
        }
        Group {
          Button("⌘K") { focused = true }.buttonStyle(.plain).keyboardShortcut("k")
            .accessibilityLabel("Search summaries")
        }
      }.padding(10).background(.background, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(focused ? Color.accentColor : .primary.opacity(0.18)))
      if let issue = prefs.issue { Text(issue).foregroundStyle(.orange) }
      if matches.isEmpty {
        Text("No visible summaries match. Try “tokens” or “CPU”, or check Widgets.").foregroundStyle(.secondary)
      }
      LazyVGrid(columns: [GridItem(prefs.layout.homeList == true ? .flexible() : .adaptive(minimum: 280),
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
              Text(item.detail).monospacedDigit().foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
            }.padding(16).frame(maxWidth: .infinity, minHeight: 90, alignment: .topLeading)
              .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
              .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.primary.opacity(0.09)))
              .contentShape(Rectangle())
          }.buttonStyle(.plain)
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
    .onAppear { readings = QuotaDashboard.homeReadings(at: Date()) }
    .onReceive(NotificationCenter.default.publisher(for: QuotaDashboard.readingsChanged)) { _ in
      readings = QuotaDashboard.homeReadings(at: Date())
    }
    .task(id: revision) { readSessions(); await load() }
    .onChange(of: query) { _, next in
      let terms = next.lowercased().split { !$0.isLetter }
      if terms.contains("week") { week = true }
      else if terms.contains("today") { week = false }
    }
    .onChange(of: week) { refresh() }
    .onChange(of: hidden) { refresh() }
    .onChange(of: active) { if active != .inactive { refresh() } }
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
    precondition(matches("Git commits", "How many commits today?"))
    precondition(!matches("Git commits", "tokens"))
    print("Home calendar and local summary search passed.")
  }
  #endif
}
