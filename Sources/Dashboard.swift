import AppKit
import Combine
import SwiftUI

// Keep tab shortcuts scoped to this window, including when Home search has focus.
private final class DashboardWindow: NSWindow {
  weak var dashboard: DashboardModel?

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
    if modifiers == .command, attachedSheet == nil, let dashboard,
       let key = event.charactersIgnoringModifiers, key == "1" || key == "2" {
      dashboard.home = key == "1"
      dashboard.scrollRequests.send(.quickStart)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

// The menu opens one reusable window. Its only automatic reads are local SQLite samples.
enum Dashboard {
  @MainActor private static var window: NSWindow?
  @MainActor private static let model = DashboardModel()

  @MainActor static func clearQuota(_ source: QuotaSource) {
    switch source {
    case .codex: model.usage = nil; model.codexError = nil
    case .gemini: model.gemini = nil; model.geminiError = nil
    case .claude: model.claude = nil
    default: break
    }
  }

  @MainActor static func checkQuota(_ source: QuotaSource, approved: ApprovedTool) {
    switch source {
    case .codex: model.checkCodex(approved: approved)
    case .gemini: model.checkGemini(approved: approved)
    default: break
    }
  }

  @MainActor static func applyClaude(_ value: CodexUsage?) { model.claude = value }

  @MainActor static func openConnections() {
    if !DashboardPreferences.shared.layout.showAI {
      DashboardPreferences.shared.change { $0.showAI = true }
    }
    show(metric: model.metric)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { model.showAIOptions() }
  }

  static func show(metric: Widget, home: Bool = false) {
    let id = metric.rawValue
    DispatchQueue.main.async {
      model.home = home
      let tiles = DashboardPreferences.shared.layout.tiles
      let requested = Widget(rawValue: id) ?? .cpu
      model.metric = tiles.contains(requested) ? requested : (tiles.first ?? .cpu)
      if !home { model.goToLatest() }
      if window == nil {
        let panel = DashboardWindow(
          contentRect: NSRect(x: 0, y: 0, width: 930, height: 780),
          styleMask: [.titled, .closable, .miniaturizable, .resizable],
          backing: .buffered, defer: false)
        panel.dashboard = model
        panel.title = profileName.map { "Ops Local · Profile \($0)" } ?? "Ops Local"
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 680, height: 510)
        panel.contentView = NSHostingView(rootView: DashboardView(model: model))
        panel.center()
        if profileName == nil { panel.setFrameAutosaveName("OpsLocalDashboard") }
        window = panel
      }
      NSApp.activate(ignoringOtherApps: true)
      if window?.isMiniaturized == true { window?.deminiaturize(nil) }
      window?.makeKeyAndOrderFront(nil)
      // The first host CPU and network readings need two counter samples.
      // Re-read the initial row once instead of showing a blank chart for a minute.
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        guard !model.home, window?.isVisible == true, !model.confirmWipe, model.chart.sampleCount <= 1 else { return }
        model.load()
      }
    }
  }

  #if OPS_TEST
    static func testLayout() {
      MainActor.assumeIsolated {
        renderFixture()
        do {
          try testQuickStartFixture()
          try testUsageFixture()
        } catch { fatalError("Dashboard fixture failed: \(error)") }
      }
    }

    @MainActor private static func testQuickStartFixture() throws {
      let files = FileManager.default
      let profile = files.temporaryDirectory.appendingPathComponent("OpsQuickStart-\(UUID())")
      try files.createDirectory(at: profile, withIntermediateDirectories: false)
      defer { try? files.removeItem(at: profile) }
      try Onboarding.set(true, for: Onboarding.completed, profile: profile)
      let meters = MeterSelection(directory: profile)
      let history = History(directory: profile)
      let model = DashboardModel(onboardingProfile: profile, meters: meters, history: history)
      let retryProfile = profile.appendingPathComponent("retry")
      let retry = DashboardModel(onboardingProfile: retryProfile, meters: meters, history: history)
      retry.finishQuickStart()
      precondition(!retry.setupCompleted && retry.setupSaveFailed)
      try files.createDirectory(at: retryProfile, withIntermediateDirectories: false)
      retry.finishQuickStart()
      precondition(retry.setupCompleted && !retry.setupSaveFailed && !Onboarding.needsQuickStart(profile: retryProfile))
      model.hours = 720
      model.saveRange()
      precondition(!model.rangeSaveFailed && history.preferredHours() == 720)
      let restoredRange = DashboardModel(onboardingProfile: profile, meters: meters, history: history)
      precondition(restoredRange.hours == 720)
      let unavailable = History(directory: profile.appendingPathComponent("missing"))
      let unsaved = DashboardModel(onboardingProfile: profile, meters: meters, history: unavailable)
      unsaved.hours = 24
      unsaved.saveRange()
      precondition(unsaved.rangeSaveFailed && unsaved.hours == 24 && history.preferredHours() == 720)
      precondition(model.setupCompleted && meters.visible == MeterSelection.defaults)
      var changes = 0
      meters.didChange = { changes += 1 }
      precondition(meters.select([.network]))
      precondition(!meters.enabled(.network) && meters.enabled(.cpu))
      precondition(!meters.select([]) && changes == 1)
      precondition(MeterSelection(directory: profile).visible == [.network])
      let other = MeterSelection(directory: profile.appendingPathComponent("missing"))
      precondition(!other.select([.ram]) && other.saveFailed)
      precondition(other.visible == MeterSelection.defaults && meters.visible == [.network])
      precondition(meters.select(MeterSelection.defaults) && changes == 2)
      precondition(!meters.iconOnly && meters.setIconOnly(true) && changes == 3)
      let compact = MeterSelection(directory: profile)
      precondition(compact.iconOnly && compact.visible == MeterSelection.defaults)
      precondition(compact.compactTarget(selected: Widget.ram.rawValue) == .ram)
      precondition(compact.compactTarget(selected: Widget.gpu.rawValue) == .cpu)
      let label = compact.compactLabel(["cpu": 23, "disk_used": 47, "gpu": 5])
      precondition(label.contains("CPU usage · 23%") && label.contains("Memory in use unavailable"))
      precondition(label.contains("SSD used 47%") && !label.contains("GPU"))
      for widget in [Widget.ram, .ssd, .network] {
        precondition(meters.setAlternate(widget, true))
      }
      let alternate = MeterSelection(directory: profile)
      precondition(alternate.iconOnly && !alternate.setAlternate(.cpu, true))
      let readings: Fields = ["ram": 29.5, "free": 2048, "disk_reclaimable": 256,
        "download": 0.0, "upload": 1.5]
      let ram = alternate.reading(.ram, readings)
      let disk = alternate.reading(.ssd, readings)
      let net = alternate.reading(.network, readings)
      precondition(ram.value == "29.5 GiB" && disk.value == "2.0 TiB")
      precondition(alternate.reading(.ssd, ["free": 500]).label == "SSD free")
      precondition(net.value == "1.5 MiB/s" && net.spoken == "Network sent 1.5 MiB/s")
      precondition(alternate.reading(.network, ["download": 3.25]).value == "—")
      precondition(alternate.compactLabel(readings).contains("SSD available · 2.0 TiB"))
      precondition(!other.alternate(.ram) && !other.setAlternate(.ram, true))
      precondition(!other.setIconOnly(true) && other.saveFailed && !other.iconOnly)
      precondition(meters.select([.network]) && meters.iconOnly && changes == 7)
      precondition(meters.compactTarget(selected: Widget.cpu.rawValue) == .network)
      precondition(meters.setIconOnly(false) && changes == 8)
      let restored = MeterSelection(directory: profile)
      precondition(!restored.iconOnly && restored.visible == [.network] && restored.alternate(.network))
      precondition(restored.setAlternate(.network, false))
      precondition(restored.reading(.network, readings).value == "0 B/s")
      try savePrivate(["iconOnly": "invalid"], to: profile.appendingPathComponent("menu-display.json"))
      precondition(!MeterSelection(directory: profile).iconOnly)
      precondition(meters.select(MeterSelection.defaults))
      let now = Date(timeIntervalSince1970: 500)
      let row: Fields = ["at": 500, "cpu": 0]
      precondition(SampleState.status(row, meter: .cpu, now: now) == .recent)
      precondition(SampleState.status(row, meter: .fans, now: now) == .unavailable)
      precondition(SampleState.status(row, meter: .cpu, now: now + 180) == .delayed)
      precondition(SampleState.status(row, meter: .cpu, now: now - 60) == .invalidClock)

      let view = NSHostingView(rootView: DashboardView(model: model))
      let window = DashboardWindow(
        contentRect: NSRect(x: 0, y: 0, width: 680, height: 510),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.dashboard = model
      window.contentView = view

      func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
      }
      func wait(for condition: () -> Bool, _ issue: String) {
        let deadline = Date.now + 2
        repeat {
          view.layoutSubtreeIfNeeded()
          if condition() { return }
          _ = RunLoop.main.run(mode: .default, before: .now + 0.02)
        } while Date.now < deadline
        preconditionFailure(issue)
      }
      wait(for: { scrollView(in: view)?.documentView != nil }, "Dashboard scroll view did not lay out")
      guard let scroll = scrollView(in: view) else { preconditionFailure("Dashboard has no scroll view") }
      let top = scroll.contentView.bounds.minY

      model.showAIOptions()
      wait(for: { abs(scroll.contentView.bounds.minY - top) > 100 }, "AI options did not scroll into view")
      model.reopenQuickStart()
      wait(for: { abs(scroll.contentView.bounds.minY - top) < 1 }, "Quick Start did not return to the top")
      precondition(!model.setupCompleted && !Onboarding.value(Onboarding.completed, profile: profile))
      model.showAIOptions()
      wait(for: { abs(scroll.contentView.bounds.minY - top) > 100 }, "AI options did not scroll from Quick Start")
      precondition(!model.setupCompleted && !Onboarding.value(Onboarding.completed, profile: profile))
      model.finishQuickStart()
      precondition(model.setupCompleted && Onboarding.value(Onboarding.completed, profile: profile))
      func command(_ key: String, modifiers: NSEvent.ModifierFlags = .command) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: key, charactersIgnoringModifiers: key,
          isARepeat: false, keyCode: key == "1" ? 18 : 19)!
        return window.performKeyEquivalent(with: event)
      }
      precondition(command("1") && model.home)
      _ = command("2", modifiers: [.command, .option])
      precondition(model.home)
      precondition(command("2") && !model.home)
      print("Dashboard reopened Quick Start from AI options and saved completion only on Done")

      let reference = 1_800_000_000
      let anchor = History(directory: profile, clock: { reference })
      try anchor.remember(hours: 1)
      for offset in [18000, 7200, 0] {
        precondition(anchor.record(["at": reference - offset, "cpu": 10 + offset / 3600]))
      }
      let pages = DashboardModel(onboardingProfile: profile, meters: meters, history: anchor)
      func waitForPage(_ end: Int?, _ value: Double) {
        wait(for: { !pages.pending }, "History navigation timed out")
        precondition(pages.failure == nil && pages.chart.through == end)
        precondition(pages.chart.latest?["cpu"] as? Double == value)
        let trend = TrendView(metric: .cpu, chart: pages.chart)
        precondition(trend.historical == (end != nil))
        if let end { precondition(trend.end == Double(end)) }
      }
      pages.load()
      waitForPage(nil, 10)
      pages.previousPage()
      waitForPage(reference - 3601, 12)
      pages.previousPage()
      waitForPage(reference - 14401, 15)
      precondition(pages.chart.earlierEnd == nil)
      pages.load()
      waitForPage(reference - 14401, 15)
      pages.nextPage()
      waitForPage(reference - 3601, 12)
      pages.goToLatest()
      waitForPage(nil, 10)
      precondition(pages.pageEnds.isEmpty && anchor.preferredHours() == 1)
      print("Dashboard skipped empty periods, retained inspection on refresh and returned to now.")
      pages.refreshRetention()
      wait(for: { !pages.retentionBusy }, "Could not read retention")
      precondition(pages.retentionDays == 0 && !pages.retentionPaused)
      pages.applyRetention(7)
      precondition(!pages.retentionBusy && pages.retentionDays == 0)
      pages.applyRetention(90)
      wait(for: { !pages.retentionBusy }, "Could not save retention")
      precondition(pages.retentionDays == 90 && !pages.retentionSaveFailed)
      pages.load(clear: true)
      wait(for: { !pages.pending }, "Could not clear history")
      precondition(pages.failure == nil && pages.chart.sampleCount == 0)
      let restoredPolicy = DashboardModel(onboardingProfile: profile, meters: meters,
        history: History(directory: profile, clock: { reference - 600 }))
      restoredPolicy.refreshRetention()
      wait(for: { !restoredPolicy.retentionBusy }, "Could not restore retention")
      precondition(restoredPolicy.retentionDays == 90)
      precondition(restoredPolicy.retentionPaused)
      restoredPolicy.applyRetention(90)
      wait(for: { !restoredPolicy.retentionBusy }, "Could not resume retention")
      precondition(restoredPolicy.retentionDays == 90 && !restoredPolicy.retentionPaused)
      restoredPolicy.applyRetention(0)
      wait(for: { !restoredPolicy.retentionBusy }, "Could not disable retention")
      precondition(restoredPolicy.retentionDays == 0 && !restoredPolicy.retentionSaveFailed)
      let file = profile.appendingPathComponent("not-a-directory")
      try Data().write(to: file)
      let blocked = DashboardModel(onboardingProfile: profile, meters: meters, history: History(directory: file))
      blocked.applyRetention(30)
      wait(for: { !blocked.retentionBusy }, "Could not verify failed retention update")
      precondition(blocked.retentionDays == nil && blocked.retentionSaveFailed)
      print("Dashboard verified retention choices, persistence after a wipe and return to unlimited history.")
    }

    @MainActor private static func testUsageFixture() throws {
      let files = FileManager.default
      let fixture = files.temporaryDirectory.appendingPathComponent(
        "OpsDashboardUsage-\(UUID().uuidString)", isDirectory: true)
      try files.createDirectory(at: fixture, withIntermediateDirectories: false)
      defer { try? files.removeItem(at: fixture) }
      let codex = fixture.appendingPathComponent("codex")
      let agy = fixture.appendingPathComponent("agy")
      let runs = fixture.appendingPathComponent("runs")
      let reset = Int(Date.now.timeIntervalSince1970) + 3600
      let codexScript = """
        #!/bin/sh
        printf 'codex\\n' >> "$(dirname "$0")/runs"
        [ "$#" -eq 1 ] && [ "$1" = app-server ] || exit 1
        IFS= read -r init
        [ "$init" = '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ops_local","version":"1.0.0"}}}' ] || exit 2
        echo '{"id":1,"result":{}}'
        IFS= read -r ready
        [ "$ready" = '{"method":"initialized","params":{}}' ] || exit 3
        IFS= read -r usage
        [ "$usage" = '{"id":2,"method":"account/rateLimits/read","params":{}}' ] || exit 4
        echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":42,"windowDurationMins":300,"resetsAt":\(reset)}}}}'
        """
      let agyScript = """
        #!/bin/sh
        printf 'agy\\n' >> "$(dirname "$0")/runs"
        [ "$#" -eq 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 1
        echo '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.75}]}]}}}'
        """
      for (file, script) in [(codex, codexScript), (agy, agyScript)] {
        try script.write(to: file, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
      }
      let connections = Connections.shared
      defer { connections.reset() }
      connections.select(.codex, file: codex)
      connections.select(.agy, file: agy)
      let saved = Connections()
      precondition(saved.selection(.codex) == codex && saved.selection(.agy) == agy)

      let model = DashboardModel()
      let dashboard = NSHostingView(rootView: DashboardView(model: model))
      dashboard.frame = NSRect(x: 0, y: 0, width: 680, height: 790)
      dashboard.layoutSubtreeIfNeeded()
      model.showAIOptions()
      let guide = NSHostingView(rootView: AISetupGuide())
      guide.layoutSubtreeIfNeeded()
      precondition(!files.fileExists(atPath: runs.path))
      model.checkCodex()
      model.checkGemini()
      let deadline = Date.now + 6
      while (model.checking || model.checkingGemini) && Date.now < deadline {
        _ = RunLoop.main.run(mode: .default, before: .now + 0.02)
      }
      precondition(!model.checking && !model.checkingGemini)
      precondition(model.usage?.windows.map(\.usedPercent) == [42])
      precondition(model.gemini?.windows.map(\.usedPercent) == [25])
      let invoked = try String(contentsOf: runs, encoding: .utf8)
      precondition(invoked.split(separator: "\n").sorted() == ["agy", "codex"])
      for absent in [codex, agy] { try files.removeItem(at: absent) }
      model.checkCodex()
      model.checkGemini()
      precondition(!model.checking && model.usage == nil)
      precondition(!model.checkingGemini && model.gemini == nil)
      precondition(model.codexError?.contains("Codex Setup") == true)
      precondition(model.geminiError?.contains("Antigravity Setup") == true)
      print("Dashboard and offline AI setup launched no tools. Explicit usage checks ran each fixture once and missing tools offered setup.")
    }

    @MainActor private static func renderFixture() {
      let sample = DashboardModel()
      sample.hours = 720
      sample.chart = History.Chart(hours: sample.hours)
      for i in (0..<45).reversed() {
        let timestamp = Int(Date.now.timeIntervalSince1970) - i * 1800
        sample.chart.append([
          "at": timestamp,
          "cpu": 25 + i % 11, "ram": 12.5, "free": 400.0,
          "download": 1.4, "cpu_temp_c": 70, "battery": 86,
        ], at: timestamp)
      }
      precondition(sample.chart.series["cpu"]?.points.count == 45)
      sample.chart.through = Int(Date.now.timeIntervalSince1970)
      sample.chart.windowEnd = sample.chart.through
      let missing = TrendView(metric: .cpu, chart: sample.chart)
      precondition(missing.comparison.contains("No CPU readings") && missing.comparisonDetail.isEmpty)
      sample.chart.previous["cpu"] = History.Baseline(mean: 9, count: 1)
      let sparse = TrendView(metric: .cpu, chart: sample.chart)
      precondition(sparse.comparison.contains("at least two") && sparse.comparisonDetail.contains("1 reading across"))
      sample.chart.previous["cpu"] = History.Baseline(mean: 19, count: 42)
      sample.chart.previous["ram"] = History.Baseline(mean: 15, count: 35)
      sample.chart.previous["download"] = History.Baseline(mean: 1.9, count: 40)
      sample.chart.previous["cpu_temp_c"] = History.Baseline(mean: 70, count: 45)
      let ramDelta = TrendView(metric: .ram, chart: sample.chart)
      precondition(ramDelta.comparison.contains("down 2.5 GiB"))
      let noUpload = TrendView(metric: .network, chart: sample.chart, sent: true)
      precondition(noUpload.chartTitle == "Sent" && noUpload.selectedCount == 0 && noUpload.prior == nil)
      let receivedDelta = TrendView(metric: .network, chart: sample.chart)
      precondition(receivedDelta.comparison.contains("down 512.0 KiB/s"))
      let temperatureDelta = TrendView(metric: .temperature, chart: sample.chart)
      precondition(temperatureDelta.comparison.contains("No change"))
      let trend = TrendView(metric: .cpu, chart: sample.chart)
      precondition(trend.comparison.contains("percentage points") && trend.comparison.contains("previous 30 days"))
      precondition(trend.comparisonDetail.contains("45 readings") && trend.comparisonDetail.contains("42 readings"))
      var timed = History.Chart(hours: 1, through: 1_800_003_599)
      timed.windowEnd = timed.through
      timed.previous["cpu"] = History.Baseline(mean: 10, count: 2)
      timed.append(["cpu": 20], at: 1_800_000_000)
      timed.append(["cpu": 30], at: 1_800_000_060)
      let bounded = TrendView(metric: .cpu, chart: timed)
      precondition(bounded.start == 1_800_000_000 && bounded.end == 1_800_003_599)
      precondition(bounded.comparisonDetail.components(separatedBy: "2 readings across 60 minute slots").count == 3)
      print("Verified metric comparison units, unavailable baselines, minimum samples and coverage labels.")
      let point = Reading(bucket: 100, time: 180_060, value: 25, count: 3)
      let label = trend.describe(point)
      precondition(label.contains("30-min mean") && label.contains("3 readings") && label.contains("25.0%"))
      let individual = TrendView(metric: .cpu, chart: History.Chart(hours: 1))
      precondition(!individual.describe(point).contains("mean"))
      let view = NSHostingView(rootView: DashboardView(model: sample))
      for width: CGFloat in [680, 930] {
        view.frame = NSRect(x: 0, y: 0, width: width, height: 790)
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
          view.cacheDisplay(in: view.bounds, to: rep)
          precondition(rep.pixelsWide >= Int(width))
        } else {
          preconditionFailure("Dashboard did not render")
        }
      }
      print("Rendered local dashboard at two widths")
    }
  #endif
}

extension Widget {
  fileprivate var historyTitle: String {
    ["CPU", "Memory", "SSD available", "GPU", "Received", "Battery", "CPU temp", "Fan 1"][rawValue]
  }

  fileprivate func display(_ value: Double?) -> String {
    guard let value else { return "—" }
    switch self {
    case .cpu, .gpu, .battery: return String(format: "%.1f%%", value)
    case .ram, .ssd: return String(format: "%.1f GiB", value)
    case .temperature: return String(format: "%.1f °C", value)
    case .network:
      if value < 1 / 1024 { return String(format: "%.0f B/s", value * 1_048_576) }
      return value < 1
        ? String(format: "%.1f KiB/s", value * 1024) : String(format: "%.2f MiB/s", value)
    case .fans: return String(format: "%.0f rpm", value)
    }
  }
}

private typealias Reading = History.Point

private enum DashboardSection: Hashable {
  case quickStart, connections
}

@MainActor private final class DashboardModel: ObservableObject {
  @Published var home = false
  @Published var chart: History.Chart
  @Published var rangeSaveFailed = false
  // A session-local stack preserves the exact route back across sleeping periods.
  @Published private(set) var pageEnds: [Int] = []
  @Published var metric = Widget.cpu
  @Published var hours: Int
  @Published var pending = false
  @Published var confirmWipe = false
  @Published private(set) var retentionDays: Int?
  @Published private(set) var retentionPaused = false
  @Published private(set) var retentionBusy = false
  @Published var retentionSaveFailed = false
  @Published var claude: CodexUsage?
  @Published var gemini: CodexUsage?
  @Published var geminiError: String?
  @Published var checkingGemini = false
  @Published var failure: String?
  @Published var checking = false
  @Published var usage: CodexUsage?
  @Published var codexError: String?
  @Published private(set) var setupCompleted: Bool
  @Published private(set) var setupSaveFailed = false
  let scrollRequests = PassthroughSubject<DashboardSection, Never>()
  private let dbQueue = DispatchQueue(label: "local.opslocal.history", qos: .userInitiated)
  private let onboardingProfile: URL?
  private let history: History
  let meters: MeterSelection

  init(onboardingProfile: URL? = profileName == nil ? nil : liveState,
       meters: MeterSelection = .shared, history: History = .shared) {
    self.history = history
    let initial = history.preferredHours()
    hours = initial
    chart = History.Chart(hours: initial)
    self.meters = meters
    self.onboardingProfile = onboardingProfile
    setupCompleted = Onboarding.value(Onboarding.completed, profile: onboardingProfile)
  }

  func reopenQuickStart() {
    setSetupCompleted(false)
    scrollRequests.send(.quickStart)
  }

  func showAIOptions() {
    home = false
    DispatchQueue.main.async { self.scrollRequests.send(.connections) }
  }

  func finishQuickStart() { setSetupCompleted(true) }

  private func setSetupCompleted(_ completed: Bool) {
    do {
      try Onboarding.set(completed, for: Onboarding.completed, profile: onboardingProfile)
      setupCompleted = completed
      setupSaveFailed = false
    } catch {
      setupSaveFailed = true
      fputs("Could not save Quick Start settings\n", stderr)
    }
  }

  func refreshRetention() { updateRetention(applying: nil) }

  func applyRetention(_ days: Int) {
    guard History.retentionOptions.contains(days),
          retentionDays != days || retentionPaused else { return }
    updateRetention(applying: days)
  }

  private func updateRetention(applying days: Int?) {
    guard !retentionBusy else { return }
    retentionBusy = true
    dbQueue.async { [history] in
      let failed: Bool
      do {
        if let days { try history.setRetention(days: days) }
        failed = false
      } catch {
        failed = true
      }
      // Read back after failed saves too. Unknown must never appear unlimited.
      let current = try? history.retentionDays()
      let paused = current == 0 ? false : try? history.retentionPaused()
      DispatchQueue.main.async {
        self.retentionDays = paused == nil ? nil : current
        self.retentionPaused = paused == true && (current ?? 0) > 0
        self.retentionBusy = false
        if let days { self.retentionSaveFailed = failed || self.retentionDays != days }
      }
    }
  }

  func saveRange() {
    do {
      try history.remember(hours: hours)
      rangeSaveFailed = false
    } catch { rangeSaveFailed = true }
  }

  func previousPage() {
    guard !pending, let earlier = chart.earlierEnd else { return }
    pageEnds.append(earlier)
    load()
  }

  func nextPage() {
    guard !pending, !pageEnds.isEmpty else { return }
    pageEnds.removeLast()
    load()
  }

  func goToLatest() {
    guard !pending else { return }
    pageEnds.removeAll()
    load()
  }

  func load(clear: Bool = false) {
    guard !pending else { return }
    if clear {
      pageEnds.removeAll()
      ScheduledReports.beginClear()
    }
    let through = pageEnds.last
    pending = true
    failure = nil
    let range = hours
    dbQueue.async { [history] in
      do {
        if clear {
          defer {
            DispatchQueue.main.async {
              ScheduledReports.endClear()
              ActivityTimeline.historyCleared()
              NotificationCenter.default.post(name: Notification.Name("opsLocalHardwareWipeFinished"), object: nil)
            }
          }
          try history.wipe()
        }
        let keys = Widget.allCases.map { metric in
          metric == .ram ? "ram_adjusted" : metric == .ssd ? "disk_available" : metric.route
        }
        var next = try history.chart(hours: range, keys: keys + ["upload"], through: through)
        for (alias, key) in [("ram", "ram_adjusted"), ("free", "disk_available")] {
          let latest = next.latest?[key]
          next.latest?[alias] = latest
          next.series[alias] = next.series[key]
          next.previous[alias] = next.previous[key]
        }
        let samples = next
        DispatchQueue.main.async {
          self.chart = samples
          self.pending = false
        }
      } catch {
        DispatchQueue.main.async {
          self.chart = History.Chart(hours: range, through: through)
          self.failure =
            clear ? "Couldn’t clear the local history." : "Couldn’t read the local history."
          self.pending = false
        }
      }
    }
  }

  func checkGemini(approved: ApprovedTool? = nil) {
    let collector = BackgroundCollection.shared
    guard !checkingGemini, let token = collector.begin(.gemini, approved: approved) else { return }
    geminiError = nil
    gemini = nil
    guard let command = approved?.file ?? Connections.shared.executable(.agy) else {
      let message = "Antigravity is unavailable. Open Antigravity Setup or choose the agy executable."
      if collector.finish(.gemini, token, usage: nil, error: message) { geminiError = message }
      return
    }
    checkingGemini = true
    let selection = Connections.shared.selection(.agy)
    GeminiStatus.read(executable: command, explicitSelection: approved?.explicitSelection ?? (selection != nil),
                     permit: token) { [weak self] result in
      self?.checkingGemini = false
      guard selection == Connections.shared.selection(.agy),
            approved.map({ command.resolvingSymlinksInPath().path == $0.canonical }) ?? true else {
        collector.finish(.gemini, token, usage: nil, error: "Tool selection changed")
        return
      }
      switch result {
      case .success(let reading):
        if collector.finish(.gemini, token, usage: reading, error: "") { self?.gemini = reading }
      case .failure(let error):
        if collector.finish(.gemini, token, usage: nil, error: error.localizedDescription) {
          self?.geminiError = error.localizedDescription
        }
      }
    }
  }

  func checkCodex(approved: ApprovedTool? = nil) {
    let collector = BackgroundCollection.shared
    guard !checking, let token = collector.begin(.codex, approved: approved) else { return }
    codexError = nil
    usage = nil
    guard let command = approved?.file ?? Connections.shared.executable(.codex) else {
      let message = "Codex is unavailable. Open Codex Setup or choose its installation."
      if collector.finish(.codex, token, usage: nil, error: message) { codexError = message }
      return
    }
    checking = true
    let selection = Connections.shared.selection(.codex)
    CodexConnector.read(executable: command, explicitSelection: approved?.explicitSelection ?? (selection != nil),
                     permit: token) { [weak self] result in
      self?.checking = false
      guard selection == Connections.shared.selection(.codex),
            approved.map({ command.resolvingSymlinksInPath().path == $0.canonical }) ?? true else {
        collector.finish(.codex, token, usage: nil, error: "Tool selection changed")
        return
      }
      switch result {
      case .success(let reading):
        if collector.finish(.codex, token, usage: reading, error: "") { self?.usage = reading }
      case .failure(let error):
        if collector.finish(.codex, token, usage: nil, error: error.localizedDescription) {
          self?.codexError = error.localizedDescription
        }
      }
    }
  }
}

private struct MeterPicker: View {
  @ObservedObject var meters: MeterSelection

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Menu bar meters").fontWeight(.semibold)
        Spacer()
        Button("CPU only") { meters.select([.cpu]) }
        Button("Essentials") { meters.select(MeterSelection.defaults) }
          .help("CPU, memory and SSD")
        Button("Performance") { meters.select([.cpu, .ram, .gpu, .network]) }
          .help("CPU, memory, GPU and network")
      }
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4),
        alignment: .leading, spacing: 8) {
        ForEach(Widget.allCases, id: \.rawValue) { meter in
          Toggle(meter.title, isOn: Binding(
            get: { meters.visible.contains(meter) },
            set: { active in
              var next = meters.visible
              if active { next.insert(meter) } else { next.remove(meter) }
              meters.select(next)
            }))
            .toggleStyle(.checkbox)
            .disabled(!meters.enabled(meter))
        }
      }
      Toggle("Icon only", isOn: Binding(
        get: { meters.iconOnly },
        set: { meters.setIconOnly($0) }))
        .toggleStyle(.checkbox)
        .help("Replace separate menu bar readings with one icon. Hover over it to see the selected readings.")
      if meters.saveFailed {
        Label("Couldn’t save these meters. Your previous selection is still active.",
          systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
      } else {
        Text(meters.iconOnly
          ? "Hover over the icon to see the selected readings. Click it for details."
          : "Keep at least one meter. Right-click a meter for units and network direction.")
          .font(.callout).foregroundStyle(.secondary)
      }
    }
  }
}

private enum SampleState {
  case recent, delayed, unavailable, invalidClock

  static func status(_ row: Fields, meter: Widget, now: Date, sent: Bool = false) -> Self {
    guard let stamp = number(row, "at"), stamp > 0 else { return .invalidClock }
    let age = now.timeIntervalSince1970 - stamp
    if age < -1 { return .invalidClock }
    if age >= 180 { return .delayed }
    return number(row, meter == .network && sent ? "upload" : meter.route) == nil ? .unavailable : .recent
  }
}

private struct DashboardView: View {
  @ObservedObject var model: DashboardModel
  @ObservedObject private var connections = Connections.shared
  @State private var showingAISetup = false
  @State private var privacyGuideUnavailable = false
  @State private var proposedRetention: Int?

  private func openPrivacyGuide() {
    guard let url = Bundle.main.url(forResource: "PRIVACY", withExtension: "md"),
          NSWorkspace.shared.open(url) else {
      privacyGuideUnavailable = true
      return
    }
  }
  @ObservedObject private var preferences = DashboardPreferences.shared
  @ObservedObject private var diagnostics = Diagnostics.shared
  private var layout: DashboardLayout { preferences.layout }
  private func title(_ widget: Widget) -> String {
    widget == .network && layout.sent ? "Sent" : widget.historyTitle
  }
  @Environment(\.controlActiveState) private var activity

  var body: some View {
    ScrollViewReader { scroller in
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Color.clear.frame(height: 0).id(DashboardSection.quickStart)
            .accessibilityHidden(true)
          if model.setupSaveFailed {
            Label("Couldn’t save Quick Start settings. Check profile access and try again.",
              systemImage: "exclamationmark.triangle")
              .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
          }
          if !model.setupCompleted {
            VStack(alignment: .leading, spacing: 9) {
              HStack {
                Label("Welcome to Ops Local", systemImage: "macbook").font(.headline)
                  .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done", action: model.finishQuickStart)
                  .accessibilityLabel("Finish Quick Start")
                  .help("Reopen Quick Start from the options menu")
              }
              Text("Hardware monitoring continues offline when you close this window. AI is optional. Use the options menu (…) for layouts, Gemini CLI sessions and hardware history backups or retention.")
                .fixedSize(horizontal: false, vertical: true)
              DisclosureGroup("Choose menu bar meters") {
                MeterPicker(meters: model.meters).padding(.top, 5)
              }
              Text("Use ⌘1 for Home and ⌘2 for This Mac. Right-click a menu bar meter for settings or to quit.")
                .font(.callout).foregroundStyle(.secondary)
              HStack {
                Button("Show AI options") {
                  if !layout.showAI { preferences.change { $0.showAI = true } }
                  DispatchQueue.main.async { model.showAIOptions() }
                }
                Button("Session folders…") { UsageMetadata.show() }
                Button("Read privacy guide", action: openPrivacyGuide)
              }
            }.panelStyle()
          }
          if model.retentionPaused, let days = model.retentionDays {
            VStack(alignment: .leading, spacing: 6) {
              Label("Automatic deletion is paused. Check your Mac’s date and time before resuming.",
                systemImage: "clock.badge.exclamationmark")
              Button("Review \(days)-day retention…") { proposedRetention = days }
                .disabled(model.retentionBusy)
            }
          }
          if diagnostics.writeFailed {
            Label("History isn’t saving. Live meters continue. Open Diagnostics for details.",
              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
          }
          if model.home {
            HomeHub { model.home = false }
          } else {
          HStack(spacing: 6) {
            if let error = model.failure {
              Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if model.pending {
              ProgressView().controlSize(.small)
              Text("Reading local samples…")
            } else if let through = model.chart.through {
              VStack(alignment: .leading, spacing: 4) {
                periodLabel(through)
                if let last = model.chart.latest, let ts = number(last, "at") {
                  let date = Date(timeIntervalSince1970: ts)
                  Label("Last sample \(date.formatted(date: .abbreviated, time: .standard))",
                    systemImage: "clock.arrow.circlepath")
                } else {
                  Text("No samples in this period")
                }
              }
            } else if let last = model.chart.latest, let ts = number(last, "at") {
              let date = Date(timeIntervalSince1970: ts)
              switch SampleState.status(last, meter: model.metric, now: .now, sent: layout.sent) {
              case .recent:
                Label("Last sample \(date.formatted(date: .abbreviated, time: .standard))",
                  systemImage: "checkmark.circle")
              case .delayed:
                Label("Delayed · \(date.formatted(date: .abbreviated, time: .standard))",
                  systemImage: "clock").foregroundStyle(.orange)
              case .unavailable:
                Label("\(title(model.metric)) unavailable in the latest sample",
                  systemImage: "minus.circle")
              case .invalidClock:
                Label("Sample time unavailable", systemImage: "clock.badge.exclamationmark")
                  .foregroundStyle(.orange)
              }
            } else {
              Text("Waiting for the first local sample")
            }
            Spacer()
            retentionMenu
          }
          .font(.callout).foregroundStyle(.secondary)
          if model.rangeSaveFailed {
            Label("Couldn’t save the history range for next launch.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange).font(.callout)
          }
          LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: layout.columns), spacing: 10
          ) {
            ForEach(layout.tiles, id: \.rawValue) { item in metricButton(item) }
          }
          TrendView(metric: model.metric, chart: model.chart, sent: layout.sent)
            .id("\(model.chart.hours)-\(model.chart.through ?? 0)-\(model.metric.rawValue)-\(layout.sent)")
          if layout.showAI {
            VStack(alignment: .leading, spacing: 12) {
              HStack {
                Text("Optional AI connections").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Automatic checks…") { BackgroundCollection.shared.show() }
              }
              Text(
                "Use your signed-in tools. A saved path applies to this Mac, including Ask AI for Codex and Claude Code. Checking usage never sends a question."
              )
              .font(.callout).foregroundStyle(.secondary)
              ConnectionWarning()
              provider(geminiMode: false)
              Divider()
              provider(geminiMode: true)
              Divider()
              HStack {
                Label("Claude Code", systemImage: "text.bubble").fontWeight(.semibold)
                Spacer()
                ConnectionPicker(tool: .claude)
                Button("Status line…") { AIWindow.showSetup() }
              }
              if let snapshot = model.claude {
                windows(snapshot)
              } else {
                Text("No current reading. Set up the status line and enable Claude in Automatic checks.")
                  .font(.callout).foregroundStyle(.secondary)
              }
              Divider()
              Label("Local model", systemImage: "desktopcomputer").fontWeight(.semibold)
              Text("In Ask AI, choose Local model to connect to a chat server running on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
            }.panelStyle().id(DashboardSection.connections)
          }
          }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 22)
      }
      .onReceive(model.scrollRequests) { section in
        scroller.scrollTo(section, anchor: .top)
      }
    }
    .safeAreaInset(edge: .top, spacing: 0) {
      header.background(Color(nsColor: .windowBackgroundColor))
    }
    .onChange(of: model.home) { _, home in if !home { model.goToLatest() } }
    .onChange(of: layout.tiles) { _, tiles in
      if !tiles.contains(model.metric) { model.metric = tiles.first ?? .cpu }
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .frame(minWidth: 680, minHeight: 510)
    .sheet(isPresented: $showingAISetup) { AISetupGuide() }
    .onAppear { model.refreshRetention() }
    .onChange(of: activity) { _, state in
      if state != .inactive && proposedRetention == nil { model.refreshRetention() }
    }
    .alert("Change hardware history retention?", isPresented: Binding(
      get: { proposedRetention != nil }, set: { if !$0 { proposedRetention = nil } }),
      presenting: proposedRetention) { days in
      Button("Cancel", role: .cancel) {}
      if days == 0 {
        Button("Keep indefinitely") { model.applyRetention(days) }
      } else {
        Button("Keep \(days) days", role: .destructive) { model.applyRetention(days) }
      }
    } message: { days in
      if days == 0 {
        Text("This profile will keep hardware samples until you clear them. Previously deleted samples can’t be restored.")
      } else {
        Text("After each successful write of a fresh hardware reading, Ops Local permanently removes up to 1,440 samples older than \(days) days from this profile. Deletion can’t be undone. Saved reports and AI usage history are separate.")
      }
    }
    .alert("Couldn’t confirm the retention change", isPresented: $model.retentionSaveFailed) {
      Button("Check again") { model.refreshRetention() }
      Button("Close", role: .cancel) {}
    } message: {
      Text("Check profile access and review the current hardware history setting in the options menu.")
    }
    .alert("Couldn’t open the privacy guide", isPresented: $privacyGuideUnavailable) {
      Button("OK", role: .cancel) {}
    } message: {
      Text("Check that PRIVACY.md is included in this copy of Ops Local and that you have an app that opens Markdown files.")
    }
    .alert("Clear all machine history?", isPresented: $model.confirmWipe) {
      Button("Cancel", role: .cancel) {}
      Button("Clear history", role: .destructive) {
        ReportWindow.clear()
        ActivityTimeline.historyCleared()
        model.load(clear: true)
      }
    } message: {
      Text(
        "Saved hardware samples in this profile will be deleted. Saved reports and quota history are separate. This can’t be undone. New readings will continue with the same retention setting."
      )
    }
    .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
      if activity != .inactive && !model.confirmWipe && proposedRetention == nil {
        model.refreshRetention()
        if !model.home { model.load() }
      }
    }
  }

  private var retentionTitle: String {
    guard let days = model.retentionDays else {
      return model.retentionBusy ? "Reading retention…" : "Retention unavailable"
    }
    if model.retentionPaused { return "Retention paused" }
    return days == 0 ? "Keep indefinitely" : "Keep \(days) days"
  }

  private var retentionMenu: some View {
    Menu {
      if let current = model.retentionDays {
        ForEach(History.retentionOptions, id: \.self) { days in
          let selected = days == current
          let title = days == 0 ? "Keep indefinitely" : "Keep \(days) days"
          Button {
            proposedRetention = days
          } label: {
            if selected {
              Label(model.retentionPaused ? "Resume \(days)-day retention…" : title, systemImage: "checkmark")
            } else {
              Text(title + "…")
            }
          }.disabled(selected && !model.retentionPaused)
        }
      } else {
        Button("Retry reading retention", action: model.refreshRetention)
      }
    } label: {
      Label("Hardware history · \(retentionTitle)", systemImage: "internaldrive")
    }
    .disabled(model.retentionBusy)
    .fixedSize()
    .help("Choose how long to keep hardware samples in this profile")
  }

  private var tools: some View {
    Menu {
      Button("Git activity…") { GitActivity.show() }
      Button("AI usage…") { QuotaDashboard.show() }
      Divider()
      Button("Mac layout…") { preferences.show() }
      Button("Diagnostics…") { Diagnostics.shared.show() }
      Button("Hardware alerts…") { HardwareAlerts.shared.show() }
    } label: {
      Label("Tools", systemImage: "wrench.and.screwdriver")
    }
    .fixedSize()
    .help("Git activity, AI usage, Mac layout, diagnostics and hardware alerts")
  }

  private func periodLabel(_ through: Int) -> some View {
    let first = Date(timeIntervalSince1970: Double(through - model.chart.hours * 3600 + 1))
    let last = Date(timeIntervalSince1970: Double(through))
    return Text("\(first.formatted(date: .abbreviated, time: .shortened)) – \(last.formatted(date: .abbreviated, time: .shortened))")
      .monospacedDigit().foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
  }

  private var pageControls: some View {
    HStack(spacing: 8) {
      Button(action: model.previousPage) {
        Label("Previous period", systemImage: "chevron.left")
      }.labelStyle(.iconOnly)
        .help("Previous period with saved samples")
        .disabled(model.chart.earlierEnd == nil)
      Button(action: model.nextPage) {
        Label("Next period", systemImage: "chevron.right")
      }.labelStyle(.iconOnly)
        .help("Next period with saved samples")
        .disabled(model.pageEnds.isEmpty)
      Button("Back to now", action: model.goToLatest)
        .disabled(model.pageEnds.isEmpty)
    }
    .disabled(model.pending)
    .controlSize(.small)
  }

  private var historyBar: some View {
    HStack(spacing: 10) {
      Picker("History range", selection: $model.hours) {
        Text("1 hour").tag(1)
        Text("24 hours").tag(24)
        Text("7 days").tag(168)
        Text("30 days").tag(720)
      }
      .labelsHidden().pickerStyle(.segmented).frame(width: 292)
      .onChange(of: model.hours) { _, _ in
        model.saveRange()
        model.goToLatest()
      }
      .disabled(model.pending)
      Spacer()
      Text(model.chart.through == nil ? "Latest period" : "Earlier period")
        .font(.callout).foregroundStyle(.secondary)
      pageControls
      Button { model.load() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        .labelStyle(.iconOnly).help("Refresh history").keyboardShortcut("r").disabled(model.pending)
    }
  }

  private var header: some View {
    VStack(spacing: 10) {
      HStack(spacing: 12) {
        Picker("Dashboard", selection: $model.home) {
          Text("Home").tag(true)
          Text("This Mac").tag(false)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 157)
          .help("Home (⌘1) or This Mac (⌘2)")
          .accessibilityHint("Command 1 opens Home. Command 2 opens This Mac.")
        Spacer()
        Button { ActivityTimeline.show() } label: { Label("Timeline", systemImage: "clock") }
          .keyboardShortcut("t", modifiers: [.command, .shift])
          .buttonStyle(.borderless)
        Button { ScheduledReports.show() } label: { Label("Reports", systemImage: "doc.text") }
          .buttonStyle(.borderless)
        tools
        Button { AIWindow.show() } label: { Label("Ask AI", systemImage: "sparkles") }
          .buttonStyle(.borderedProminent).keyboardShortcut("j")
        Menu {
          Button("Quick start", action: model.reopenQuickStart)
          Button("Dashboard layouts…") { LayoutTransfer.show() }
          Divider()
          Button("Session activity…") { UsageMetadata.show() }
          Button("Gemini CLI sessions…") { GeminiSessions.show() }
          Divider()
          retentionMenu
          Button("Transfer hardware history…") { HistoryTransfer.show() }
            .help("Export a backup of hardware readings or preview a file to import missing minutes")
          if !model.home {
            Button("Hardware report…") {
              ReportWindow.show(model.chart, selection: model.meters.visible)
            }.disabled(model.pending || model.chart.sampleCount == 0 || model.failure != nil)
            Button("Clear history…", role: .destructive) { model.confirmWipe = true }
              .disabled(model.pending)
          }
          Divider()
          Button("Privacy guide", action: openPrivacyGuide)
          Button("Software updates…") { AppUpdates.shared.show() }
        } label: {
          Label(model.home ? "Dashboard options" : "History options", systemImage: "ellipsis.circle")
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly).fixedSize()
          .help("Quick Start, dashboard layouts, AI sessions, hardware history and privacy")
          .accessibilityHint("Includes layouts, Gemini CLI sessions, and hardware history export and import")
      }
      if !model.home { historyBar }
    }
    .padding(.horizontal, 22)
    .padding(.top, 12)
    .padding(.bottom, 6)
    .overlay(alignment: .bottom) { Divider() }
  }

  private func metricButton(_ item: Widget) -> some View {
    let selected = item == model.metric
    let raw = model.chart.latest.flatMap { number($0, item == .network && layout.sent ? "upload" : item.route) }
    let value = item.display(raw)
    let tint = raw == nil || value == "—" ? Color.secondary : Color(nsColor: item.color)
    return Button {
      model.metric = item
    } label: {
      VStack(alignment: .leading, spacing: 7) {
        Label {
          Text(title(item))
        } icon: {
          Image(systemName: item.symbol).foregroundStyle(tint)
        }.font(.callout.weight(.medium))
        Text(value).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1)
          .minimumScaleFactor(0.74)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(13).contentShape(Rectangle())
      .background(
        selected ? tint.opacity(0.10) : Color(nsColor: .controlBackgroundColor),
        in: RoundedRectangle(cornerRadius: 12)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 12)
          .stroke(selected ? tint : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(title(item) + ", " + (value == "—" ? "Unavailable" : value))
    .accessibilityAddTraits(selected ? .isSelected : [])
    .help("Chart " + title(item) + (raw == nil ? " · No reading" : ""))
  }

  @ViewBuilder private func provider(geminiMode: Bool) -> some View {
    let tool: LocalTool = geminiMode ? .agy : .codex
    let name = geminiMode ? "Antigravity" : "Codex"
    let unavailable = !connections.unreadable && connections.executable(tool) == nil
    let busy = geminiMode ? model.checkingGemini : model.checking
    let error = geminiMode ? model.geminiError : model.codexError
    let result = geminiMode ? model.gemini : model.usage
    HStack {
      Label(
        geminiMode ? "Gemini · Antigravity" : "Codex",
        systemImage: geminiMode ? "sparkle" : "terminal"
      )
      .fontWeight(.semibold)
      Spacer()
      if busy { ProgressView().controlSize(.small) }
      ConnectionPicker(tool: tool).disabled(busy)
      Button("Check usage") {
        if geminiMode { model.checkGemini() } else { model.checkCodex() }
      }
      .accessibilityLabel(geminiMode ? "Check Antigravity usage" : "Check Codex usage")
      .accessibilityIdentifier(geminiMode ? "check-antigravity-usage" : "check-codex-usage")
      .disabled(busy)
    }
    if unavailable {
      HStack {
        Text(error ?? "\(name) is unavailable.").font(.callout).foregroundStyle(.secondary)
        Spacer()
        Button("\(name) Setup…") { showingAISetup = true }
      }
    } else {
      Text(
        geminiMode
          ? "Checks limits in Antigravity (agy) only. May contact Google."
          : "Checks your signed-in Codex limits on request. May contact OpenAI."
      )
      .font(.callout).foregroundStyle(.secondary)
    }
    if !unavailable, let error {
      Text(error).foregroundStyle(.secondary).textSelection(.enabled)
    }
    if let result { windows(result, antigravity: geminiMode) }
  }

  @ViewBuilder private func limitRow(
    _ item: CodexWindow, countdown: Bool, usage: CodexUsage, now: Date
  ) -> some View {
    let expired = (item.resetsAt ?? .distantFuture) <= now
    HStack {
      Text(item.label).fontWeight(.medium)
      Spacer()
      if expired {
        Text("Expired").foregroundStyle(.secondary)
      } else if !usage.isCurrent(at: now) {
        Text("Last read · \(item.usedPercent, specifier: "%.1f")% used")
          .monospacedDigit().foregroundStyle(.secondary)
      } else {
        Text("\(item.usedPercent, specifier: "%.1f")% used").monospacedDigit()
        if countdown {
          let full =
            item.usedPercent == 0
            && abs((item.resetsAt?.timeIntervalSince(usage.observedAt) ?? 0) - 18000) < 120
          if let reset = item.resetsAt {
            let minutes = Int(ceil(reset.timeIntervalSince(now) / 60))
            let time = String(format: "%d:%02d", minutes / 60, minutes % 60)
            Text(full ? "5:00 ready · reset may roll" : "\(time) left")
              .monospacedDigit().foregroundStyle(.secondary)
              .help("Reported reset \(reset.formatted(date: .abbreviated, time: .standard))")
          } else {
            Text(full ? "Full · reset may roll" : "Reset time unavailable").foregroundStyle(
              .secondary)
          }
        } else if let reset = item.resetsAt {
          Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(
            .secondary)
        }
      }
    }
    if !expired && usage.isCurrent(at: now) { ProgressView(value: item.usedPercent, total: 100) }
  }

  @ViewBuilder private func windows(_ usage: CodexUsage, antigravity: Bool = false) -> some View {
    // Invalidate cached limits even when history refresh is paused.
    // No provider requests are made by this view's timer.
    TimelineView(.periodic(from: usage.observedAt, by: 60)) { _ in
      let now = Date.now
      let stale = !usage.isCurrent(at: now)
      VStack(alignment: .leading, spacing: 12) {
        ForEach(Array(usage.windows.enumerated()), id: \.offset) { _, item in
          let shortWindow = antigravity && item.windowMinutes == 300
          limitRow(item, countdown: shortWindow, usage: usage, now: now)
        }
        if usage.windows.isEmpty { Text("No usage limits reported.") }
        if !stale, let n = usage.resetCredits { Text("Early refills available · \(n)") }
        HStack(spacing: 4) {
          if stale { Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange) }
          Text(
            "\(stale ? "Stale · " : "")Last read \(usage.observedAt.formatted(date: .abbreviated, time: .standard))"
          )
          .foregroundStyle(stale ? Color.primary : Color.secondary)
        }.font(.callout)
      }
    }
  }
}

extension View {
  fileprivate func panelStyle() -> some View {
    padding(18)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08)))
  }
}

private final class Cursor: ObservableObject {
  @Published var index: Int?
}

private struct AISetupGuide: View {
  @Environment(\.dismiss) private var dismiss

  private var instructions: AttributedString {
    guard let file = Bundle.main.url(forResource: "AI_SETUP", withExtension: "md"),
      let markdown = try? String(contentsOf: file, encoding: .utf8),
      let text = try? AttributedString(
        markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return AttributedString("The AI setup guide is missing from this copy of Ops Local.") }
    return text
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Connect AI tools").font(.title2.bold()).accessibilityAddTraits(.isHeader)
      ScrollView {
        Text(instructions).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
      }
      HStack {
        Spacer()
        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(22)
    .frame(width: 500, height: 370)
  }
}

private struct TrendView: View {
  let metric: Widget
  let hours: Int
  let data: [Reading]
  let minimum: Double
  let maximum: Double
  let mean: Double
  let start: Double
  let end: Double
  let historical: Bool
  @StateObject private var cursor = Cursor()
  private var tint: Color { Color(nsColor: metric.color) }
  let readingCount: String
  let minutes: Int
  let selectedCount: Int
  let prior: History.Baseline?
  let previousEnd: Int?

  let chartTitle: String
  init(metric: Widget, chart: History.Chart, sent: Bool = false) {
    let key = sent && metric == .network ? "upload" : metric.route
    chartTitle = key == "upload" ? "Sent" : metric.historyTitle
    self.metric = metric
    hours = chart.hours
    prior = chart.previous[key]
    previousEnd = chart.previousEnd
    minutes = chart.minutes
    let series = chart.series[key] ?? History.Series()
    data = series.points
    selectedCount = series.count
    minimum = series.minimum
    maximum = series.maximum
    mean = series.mean
    readingCount = series.count == 1 ? "1 reading" : "\(series.count.formatted()) readings"
    historical = chart.through != nil
    let upper = (chart.through ?? chart.windowEnd).map(Double.init) ?? max(Date.now.timeIntervalSince1970, data.last?.time ?? 0)
    end = upper
    start = chart.windowStart.map(Double.init) ?? upper - Double(chart.hours * 3600)
  }

  private var periodName: String {
    switch hours {
    case 1: return "previous hour"
    case 24: return "previous 24 hours"
    case 168: return "previous 7 days"
    default: return "previous 30 days"
    }
  }

  var comparison: String {
    guard let prior else { return "No \(chartTitle) readings in the \(periodName)." }
    guard selectedCount >= 2 && prior.count >= 2 else {
      return "Mean comparison needs at least two readings in each period."
    }
    let delta = mean - prior.mean
    let absolute = abs(delta)
    let change: String
    if !delta.isFinite || metric.display(absolute) == metric.display(0) {
      change = delta.isFinite ? "No change at this precision" : "Change unavailable"
    } else {
      let amount: String
      switch metric {
      case .cpu, .gpu, .battery:
        let points = String(format: "%.1f", absolute)
        amount = points + (points == "1.0" ? " percentage point" : " percentage points")
      default:
        amount = metric.display(absolute)
      }
      change = "Mean \(delta > 0 ? "up" : "down") \(amount)"
    }
    return "\(change) · \(metric.display(prior.mean)) mean in the \(periodName)"
  }

  var comparisonDetail: String {
    guard let prior, let previousEnd else { return "" }
    let first = Date(timeIntervalSince1970: Double(previousEnd - hours * 3600 + 1))
    let last = Date(timeIntervalSince1970: Double(previousEnd))
    let dates = first.formatted(date: .abbreviated, time: .shortened) + " – "
      + last.formatted(date: .abbreviated, time: .shortened)
    let count = prior.count == 1 ? "1 reading" : "\(prior.count.formatted()) readings"
    // A partial first or last minute can hold a reading. Use the exact SQL
    // interval, rather than assuming a fixed number of rows per hour.
    let selectedMinutes = Int(end) / 60 - Int(start) / 60 + 1
    let priorMinutes = previousEnd / 60 - (previousEnd - hours * 3600 + 1) / 60 + 1
    let selected = "Selected · \(readingCount) across \(selectedMinutes.formatted()) minute slots"
    let previous = "\(dates) · \(count) across \(priorMinutes.formatted()) minute slots"
    return "\(selected). \(previous). Gaps excluded."
  }

  // Use one description for hover, keyboard inspection and VoiceOver.
  // A grouped point is an interval mean, never a reading at the midpoint.
  func describe(_ point: Reading) -> String {
    let value = metric.display(point.value)
    if minutes == 1 {
      let at = Date(timeIntervalSince1970: point.time)
      return "\(at.formatted(date: .abbreviated, time: .shortened)) · \(value)"
    }
    let start = Date(timeIntervalSince1970: Double(point.bucket * minutes * 60))
    let count = point.count == 1 ? "1 reading" : "\(point.count) readings"
    return "\(start.formatted(date: .abbreviated, time: .shortened)) · \(minutes)-min mean \(value) · \(count)"
  }

  private func nearest(_ time: Double) -> Int {
    var lower = 0
    var upper = data.count - 1
    while lower < upper {
      let middle = (lower + upper) / 2
      if data[middle].time < time { lower = middle + 1 } else { upper = middle }
    }
    if lower > 0 && time - data[lower - 1].time < data[lower].time - time { return lower - 1 }
    return lower
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(chartTitle).font(.headline)
        Spacer()
        if !data.isEmpty {
          Text(
            "Low \(metric.display(minimum))   ·   Mean \(metric.display(mean))   ·   Peak \(metric.display(maximum))"
          )
          .font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }
      }
      if data.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: metric.symbol).font(.title2).foregroundStyle(tint)
          Text(historical ? "No readings in this period" : "No readings yet").font(.headline)
          Text(historical ? "Try another period or choose a different measurement."
            : "This chart fills as your Mac reports this measurement. Some sensors aren’t available on every Mac.")
          .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 350)
        }.frame(maxWidth: .infinity, minHeight: 176)
      } else {
        graph(data)
        if previousEnd != nil {
          VStack(alignment: .leading, spacing: 4) {
            Text(comparison).font(.callout).fontWeight(.medium)
            if prior != nil { Text(comparisonDetail).font(.caption).foregroundStyle(.secondary) }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("\(chartTitle) mean comparison")
          .accessibilityValue(comparison + (comparisonDetail.isEmpty ? "" : ". " + comparisonDetail))
        }
      }
    }.panelStyle()
  }

  private func graph(_ data: [Reading]) -> some View {
    let percentage = metric == .cpu || metric == .gpu || metric == .battery
    let margin = max((maximum - minimum) * 0.12, metric == .fans ? 100 : 0.1)
    let low = percentage || metric == .network ? 0 : max(0, minimum - margin)
    let high = percentage ? 100 : maximum + margin
    let selected: Reading? = cursor.index.flatMap { data.indices.contains($0) ? data[$0] : nil }
    return VStack(spacing: 5) {
      HStack(spacing: 10) {
        Canvas { context, size in
          for y in [CGFloat.zero, size.height / 2, size.height] {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: y))
            line.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(
              line, with: .color(.secondary.opacity(0.22)),
              style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
          }
          var line = Path()
          var previous: Int?
          for p in data {
            let x = (p.time - start) / (end - start) * size.width
            let y = (1 - (p.value - low) / (high - low)) * size.height
            let pt = CGPoint(x: x, y: y)
            if let last = previous, p.bucket == last + 1 {
              line.addLine(to: pt)
            } else {
              line.move(to: pt)
              context.fill(
                Path(ellipseIn: CGRect(x: x - 2, y: y - 2, width: 4, height: 4)), with: .color(tint)
              )
            }
            previous = p.bucket
          }
          context.stroke(
            line, with: .color(tint), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
          if let p = selected {
            let x = (p.time - start) / (end - start) * size.width
            var rule = Path()
            rule.move(to: CGPoint(x: x, y: 0))
            rule.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(rule, with: .color(.secondary))
          }
        }
        .overlay(
          GeometryReader { proxy in
            Color.clear.contentShape(Rectangle()).onContinuousHover { state in
              switch state {
              case .active(let loc):
                let i = nearest(start + loc.x / max(1, proxy.size.width) * (end - start))
                if i != cursor.index { cursor.index = i }
              case .ended: cursor.index = nil
              }
            }
          }
        )
        .focusable()
        .onKeyPress(.leftArrow) {
          cursor.index = max(0, min(data.count - 1, (cursor.index ?? data.count) - 1))
          return .handled
        }
        .onKeyPress(.rightArrow) {
          cursor.index = min(data.count - 1, (cursor.index ?? -1) + 1)
          return .handled
        }
        .onKeyPress(.escape) {
          cursor.index = nil
          return .handled
        }
        .accessibilityLabel("History of \(chartTitle), \(readingCount).")
        .accessibilityHint("Use the arrow keys to inspect readings. Escape clears the selection.")
        .accessibilityValue((selected ?? data.last).map(describe) ?? "No readings")
        VStack(alignment: .trailing) {
          Text(metric.display(high))
          Spacer()
          Text(metric.display(low))
        }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
      }.frame(height: 150)
      HStack {
        Text(
          Date(timeIntervalSince1970: start).formatted(
            date: hours >= 24 ? .abbreviated : .omitted, time: .shortened))
        Spacer()
        if let p = selected {
          Text(describe(p))
          .fontWeight(.semibold).foregroundStyle(tint)
        } else {
          Text(minutes == 1 ? "\(readingCount) · Gaps indicate missing samples"
            : "\(readingCount) · \(minutes)-min averages · Gaps are empty intervals")
        }
        Spacer()
        Text(historical ? Date(timeIntervalSince1970: end).formatted(
          date: hours >= 24 ? .abbreviated : .omitted, time: .shortened) : "Now")
      }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
    }
  }
}
