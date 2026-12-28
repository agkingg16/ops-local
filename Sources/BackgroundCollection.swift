import AppKit
import Combine
import SwiftUI

private struct Schedule: Codable {
  var enabled = false
  var minutes = 5
  var tool: ApprovedTool?
}

@MainActor final class BackgroundCollection: ObservableObject {
  static let shared: BackgroundCollection = {
    let model = BackgroundCollection(directory: liveState)
    // Selection changes are synchronous. Waiting for a SwiftUI redraw can
    // invalidate a newer manual request, or miss changes with no open view.
    for (key, source) in [("codex", QuotaSource.codex), ("agy", QuotaSource.gemini)] {
      Connections.shared.$paths.map { $0[key] }.removeDuplicates().dropFirst()
        .sink { [weak model] _ in model?.changed(source) }
        .store(in: &model.observers)
    }
    return model
  }()
  private var observers = Set<AnyCancellable>()
  static let sources: [QuotaSource] = [.codex, .gemini, .claude, .duet]
  static let intervals = [1, 5, 10, 15, 30, 60]
  private let file: URL
  private var timer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var retryAfterPending = Set<QuotaSource>()
  private var window: NSWindow?
  private var due: [QuotaSource: Date] = [:]
  private var expires = [QuotaSource: Date]()
  private static let approvalMessage = "Approval required. Review the installation, then switch checks off and on."
  @Published private var approvalRequired = Set<QuotaSource>()
  func status(_ source: QuotaSource, now: Date) -> String {
    if !enabled(source) { return "Off" }
    if source == .codex || source == .gemini {
      let tool = settings[source.id]?.tool
      if tool?.identity == nil || tool?.launch == nil || approvalRequired.contains(source) {
        return Self.approvalMessage
      }
    }
    if let expiresAt = expires[source], let checkedAt = checked[source],
       (now >= expiresAt || now < checkedAt) { return "Reading expired · awaiting next check" }
    return states[source] ?? "Waiting for check"
  }

  private var pending = [QuotaSource: QuotaReadPermit]()
  @Published private(set) var unsavedStop = false
  private var panel = PanelFreshness()
  @Published private var settings: [String: Schedule] = [:]
  @Published private(set) var states: [QuotaSource: String] = [:]
  @Published private(set) var checked: [QuotaSource: Date] = [:]
  @Published private(set) var warning = ""
  private(set) var valid = true

  private init(directory: URL) {
    file = directory.appendingPathComponent("collection.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    do {
      guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
        info.st_nlink == 1, info.st_mode & 0o077 == 0, (1...32768).contains(info.st_size),
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 32768),
        data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
      let stored = try JSONDecoder().decode([String: Schedule].self, from: data)
      guard stored.allSatisfy({ key, value in
        Self.sources.contains(where: { $0.id == key }) && Self.intervals.contains(value.minutes)
      }) else { throw CocoaError(.fileReadCorruptFile) }
      settings = stored
    } catch {
      valid = false
      warning = "Couldn’t read collection.json. Automatic checks are paused. No settings were overwritten."
    }
  }

  func enabled(_ source: QuotaSource) -> Bool { settings[source.id]?.enabled == true }
  func interval(_ source: QuotaSource) -> Int { settings[source.id]?.minutes ?? 5 }

  private func resolved(_ source: QuotaSource) -> ApprovedTool? {
    let tool: LocalTool
    switch source {
    case .codex: tool = .codex
    case .gemini: tool = .agy
    default: return nil
    }
    guard let file = Connections.shared.executable(tool) else { return nil }
    // The original path matters too. An explicit script may use its sibling Node.
    return ApprovedTool.resolve(file, explicitSelection: Connections.shared.selection(tool) != nil)
  }

  private func approved(_ source: QuotaSource, current: ApprovedTool?) -> ApprovedTool? {
    guard enabled(source), let expected = settings[source.id]?.tool, expected.identity != nil, expected.launch != nil,
          expected == current else { return nil }
    return expected
  }

  func setInterval(_ source: QuotaSource, minutes: Int) {
    guard valid, Self.intervals.contains(minutes), interval(source) != minutes else { return }
    var schedule = settings[source.id] ?? Schedule()
    schedule.minutes = minutes
    guard save(schedule, for: source, stopping: false) else { return }
    // Changing cadence neither approves another tool nor cancels the current reading.
    due[source] = schedule.enabled ? Date().addingTimeInterval(Double(minutes * 60)) : nil
    reschedule()
  }

  func configure(_ source: QuotaSource, enabled active: Bool, minutes: Int) {
    guard valid, Self.intervals.contains(minutes) else { return }
    guard enabled(source) != active else {
      setInterval(source, minutes: minutes)
      return
    }
    let path = active ? resolved(source) : nil
    if active && (source == .codex || source == .gemini) && path == nil {
      warning = "Choose a working tool in AI connections before enabling automatic checks."
      return
    }
    let schedule = Schedule(enabled: active, minutes: minutes, tool: path)
    if !active { pending[source]?.cancel() }
    guard save(schedule, for: source, stopping: !active) else { return }
    pending[source]?.cancel()
    due[source] = nil
    approvalRequired.remove(source)
    if !active {
      expires[source] = nil
      checked[source] = nil
      retryAfterPending.remove(source)
      states[source] = "Automatic checks off"
      Dashboard.clearQuota(source)
      QuotaDashboard.disconnected(source)
    }
    if active { states[source] = "Waiting for check" }
    reschedule()
  }

  private func save(_ schedule: Schedule, for source: QuotaSource, stopping: Bool) -> Bool {
    var next = settings
    next[source.id] = schedule
    return persist(next, stopping: stopping)
  }

  func retryStop() {
    guard valid, unsavedStop else { return }
    _ = persist(settings, stopping: true)
  }

  private func persist(_ next: [String: Schedule], stopping: Bool) -> Bool {
    do {
      let data = try JSONEncoder().encode(next)
      guard data.count <= 32768 else { throw CocoaError(.fileWriteUnknown) }
      try data.write(to: file, options: .atomic)
      warning = ""
      unsavedStop = false
    } catch {
      guard stopping else {
        warning = "Couldn’t save this setting. The previous choice remains active."
        return false
      }
      unsavedStop = true
      warning = "Stopped for this session. Couldn’t save the off setting. Retry before quitting."
    }
    settings = next
    return true
  }

  func start() {
    if wakeObserver == nil {
      wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        Task { @MainActor in self?.reschedule() }
      }
    }
    reschedule()
  }

  // Coalesce missed intervals after wake. A backwards clock change must not
  // silence an enabled source until the original future date.
  private func dueSources(at now: Date) -> [QuotaSource] {
    Self.sources.filter { source in
      guard enabled(source) else { return false }
      let period = Double(interval(source) * 60)
      if let date = due[source], date > now, date.timeIntervalSince(now) <= period { return false }
      due[source] = now.addingTimeInterval(period)
      if pending[source] != nil {
        retryAfterPending.insert(source)
        return false
      }
      return true
    }
  }

  private func reschedule() {
    timer?.invalidate()
    timer = nil
    #if !OPS_TEST
    for source in dueSources(at: Date()) { poll(source) }
    guard let next = Self.sources.filter({ enabled($0) }).compactMap({ due[$0] }).min() else { return }
    let wake = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.reschedule() }
    }
    wake.tolerance = 5
    RunLoop.main.add(wake, forMode: .common)
    timer = wake
    #endif
  }

  private func poll(_ source: QuotaSource) {
    guard enabled(source), pending[source] == nil else { return }
    if source == .codex || source == .gemini {
      guard let expected = approved(source, current: resolved(source)) else {
        expires[source] = nil
        approvalRequired.insert(source)
        states[source] = Self.approvalMessage
        Dashboard.clearQuota(source)
        QuotaDashboard.failed(source)
        return
      }
      approvalRequired.remove(source)
      Dashboard.checkQuota(source, approved: expected)
      return
    }
    guard let token = begin(source) else { return }
    if source == .claude {
      let value = ClaudeStatus.latest()
      if finish(source, token, usage: value, error: "No fresh status-line reading.") {
        Dashboard.applyClaude(value)
      }
    } else if source == .duet {
      Task {
        let result = await Task.detached(priority: .utility) { () -> Result<Double, PanelReadError> in
          do { return .success(try DuetPanelReader.read(permit: token)) }
          catch { return .failure(error as? PanelReadError ?? .incomplete) }
        }.value
        guard !token.cancelled else {
          finish(source, token, usage: nil, error: "")
          return
        }
        do {
          let value = try panel.accept(result.get(), now: Date())
          _ = finish(source, token, usage: value, error: "")
        } catch {
          _ = finish(source, token, usage: nil, error: (error as? PanelReadError ?? .incomplete).rawValue)
        }
      }
    }
  }

  func begin(_ source: QuotaSource, approved: ApprovedTool? = nil) -> QuotaReadPermit? {
    guard pending[source] == nil else { return nil }
    if let approved, self.approved(source, current: approved) == nil { return nil }
    let token = QuotaReadPermit(approved: approved)
    pending[source] = token
    expires[source] = nil
    states[source] = "Checking…"
    return token
  }

  @discardableResult
  func finish(_ source: QuotaSource, _ token: QuotaReadPermit, usage: CodexUsage?, error: String) -> Bool {
    guard pending[source] === token else { return false }
    pending[source] = nil
    defer {
      if retryAfterPending.remove(source) != nil && enabled(source) {
        due[source] = nil
        reschedule()
      }
    }
    guard !token.cancelled else { return false }
    if let expected = token.approved, approved(source, current: resolved(source)) != expected {
      approvalRequired.insert(source)
      states[source] = Self.approvalMessage
      Dashboard.clearQuota(source)
      QuotaDashboard.failed(source)
      return false
    }
    let now = Date()
    checked[source] = now
    let validWindows = usage?.windows.filter {
      (0...100).contains($0.usedPercent) && ($0.resetsAt ?? .distantFuture) > now
    } ?? []
    guard let usage, usage.isCurrent(at: now), !validWindows.isEmpty else {
      states[source] = error.isEmpty ? "No current reading" : error
      Dashboard.clearQuota(source)
      QuotaDashboard.failed(source)
      return usage == nil
    }
    let lastWindow = validWindows.map { $0.resetsAt ?? .distantFuture }.max() ?? now
    expires[source] = min(usage.observedAt.addingTimeInterval(900), lastWindow)
    states[source] = "Read at " + usage.observedAt.formatted(date: .abbreviated, time: .standard)
    QuotaDashboard.record(source, usage)
    return true
  }

  func changed(_ source: QuotaSource) {
    pending[source]?.cancel()
    if enabled(source) {
      configure(source, enabled: false, minutes: interval(source))
      return
    }
    expires[source] = nil
    states[source] = "Tool selection changed"
    Dashboard.clearQuota(source)
    QuotaDashboard.failed(source)
  }

  func show() {
    if window == nil {
      let panel = NSWindow(contentRect: .init(x: 0, y: 0, width: 595, height: 640),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      panel.title = "Background collection · " + (profileName ?? "Ops Local")
      let host = NSHostingView(rootView: CollectionPanel(model: self))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = .init(width: 525, height: 450)
      panel.setContentSize(.init(width: 595, height: 640))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

private struct CollectionPanel: View {
  @ObservedObject var model: BackgroundCollection
  private func note(_ source: QuotaSource) -> String {
    switch source {
    case .codex: return "Reads limits using your signed-in Codex app or CLI. May contact OpenAI."
    case .gemini: return "Uses Antigravity’s usage command. May contact Google. Gemini web limits are separate."
    case .claude: return "Checks only the local status-line file for this profile. Configure the Claude Code status line first."
    case .duet: return "Reads the weekly All models percentage from the open English Settings → Usage panel. Requires system-wide Accessibility access. No thread scans or automatic refresh clicks."
    }
  }

  private func row(_ source: QuotaSource) -> some View {
    return VStack(alignment: .leading, spacing: 7) {
      HStack {
        Toggle(source == .gemini ? "Antigravity" : source.title, isOn: Binding(
          get: { model.enabled(source) },
          set: { on in model.configure(source, enabled: on, minutes: model.interval(source)) }
        )).toggleStyle(.switch)
        Spacer()
        Picker("Every", selection: Binding(get: { model.interval(source) }, set: { n in
          model.setInterval(source, minutes: n)
        })) {
          ForEach(BackgroundCollection.intervals, id: \.self) { n in Text("\(n) min").tag(n) }
        }.frame(width: 145)
      }
      Text(note(source)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      TimelineView(.periodic(from: .now, by: 10)) { _ in
        Text(model.status(source, now: Date())).font(.caption).fixedSize(horizontal: false, vertical: true)
      }
    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Automatic limit checks").font(.title.bold())
      Text("Each switch starts the first check immediately. No prompts are sent. Checks continue with the dashboard closed and stop when you quit Ops Local.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if model.unsavedStop {
        HStack {
          Text("Unsaved off settings may resume on launch.").foregroundStyle(.orange)
          Button("Retry saving off") { model.retryStop() }
        }
      } else if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.orange) }
      ScrollView {
        VStack(spacing: 10) {
          ForEach(BackgroundCollection.sources) { source in row(source) }
        }
      }.disabled(!model.valid)
      Text("Readings may expire before the next check. History and the floating pill have separate settings.")
        .font(.caption).foregroundStyle(.secondary)
      HStack {
        Button("Choose tools…") { Dashboard.openConnections() }
        Spacer()
        Button("AI usage…") { QuotaDashboard.show() }
      }
    }.padding(20)
  }
}

#if OPS_TEST
extension BackgroundCollection {
  static func test() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let instance = BackgroundCollection(directory: folder)
    precondition(Self.sources.allSatisfy { !instance.enabled($0) })
    instance.configure(.claude, enabled: true, minutes: 10)
    instance.configure(.claude, enabled: true, minutes: 2)
    let restored = BackgroundCollection(directory: folder)
    precondition(restored.enabled(.claude) && restored.interval(.claude) == 10)
    let stamp = Date()
    precondition(restored.dueSources(at: stamp) == [.claude])
    precondition(restored.dueSources(at: stamp.addingTimeInterval(599)).isEmpty)
    let wake = stamp.addingTimeInterval(36_000)
    precondition(restored.dueSources(at: wake) == [.claude])
    precondition(restored.dueSources(at: wake).isEmpty)
    precondition(restored.dueSources(at: stamp) == [.claude])
    let reading = CodexUsage(windows: [CodexWindow(label: "Weekly", usedPercent: 0,
      resetsAt: Date().addingTimeInterval(120), windowMinutes: 10080)], observedAt: Date(), resetCredits: nil)
    let snapshotToken = restored.begin(.claude)!
    precondition(restored.finish(.claude, snapshotToken, usage: reading, error: ""))
    precondition(restored.status(.claude, now: Date()).hasPrefix("Read at"))
    precondition(restored.status(.claude, now: Date().addingTimeInterval(121)).contains("expired"))
    let mixed = CodexUsage(windows: reading.windows + [
      CodexWindow(label: "Invalid", usedPercent: 101, resetsAt: nil, windowMinutes: 300)
    ], observedAt: Date(), resetCredits: nil)
    let mixedToken = restored.begin(.claude)!
    precondition(restored.finish(.claude, mixedToken, usage: mixed, error: ""))
    precondition(restored.status(.claude, now: Date().addingTimeInterval(121)).contains("expired"))
    let token = restored.begin(.claude)!
    precondition(restored.begin(.claude) == nil)
    restored.configure(.claude, enabled: false, minutes: 10)
    restored.configure(.claude, enabled: true, minutes: 60)
    precondition(restored.dueSources(at: stamp).isEmpty)
    precondition(!restored.finish(.claude, token, usage: nil, error: "ignored"))
    precondition(restored.dueSources(at: stamp) == [.claude])
    let another = restored.begin(.claude)!
    restored.configure(.claude, enabled: false, minutes: 10)
    precondition(!restored.finish(.claude, another, usage: nil, error: "ignored"))
    precondition(restored.dueSources(at: wake).isEmpty)
    ClaudeStatus.testFreshness()
    let toolID = ApprovedTool.Identity(device: 1, inode: 2)
    let original = ApprovedTool(command: "/a/codex", canonical: "/app/codex", explicitSelection: true, identity: toolID, launch: .direct)
    restored.settings[QuotaSource.codex.id] = Schedule(enabled: true, minutes: 5, tool: original)
    restored.setInterval(.codex, minutes: 30)
    let saved = BackgroundCollection(directory: folder)
    precondition(saved.interval(.codex) == 30 && saved.approved(.codex, current: original) == original)
    for alt in [ApprovedTool(command: "/b/codex", canonical: "/app/codex", explicitSelection: true, identity: toolID, launch: .direct),
                ApprovedTool(command: "/a/codex", canonical: "/other/codex", explicitSelection: true, identity: toolID, launch: .direct),
                ApprovedTool(command: "/a/codex", canonical: "/app/codex", explicitSelection: false, identity: toolID, launch: .direct)] {
      precondition(saved.approved(.codex, current: alt) == nil)
    }
    let cli = folder.appendingPathComponent("codex")
    try Data("fixture".utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let initial = ApprovedTool.resolve(cli, explicitSelection: true)!
    var legacy = initial
    legacy.identity = nil
    saved.settings[QuotaSource.codex.id]?.tool = legacy
    precondition(saved.approved(.codex, current: legacy) == nil)
    legacy = initial
    legacy.launch = nil
    saved.settings[QuotaSource.codex.id]?.tool = legacy
    saved.setInterval(.codex, minutes: 15)
    let oldSchedule = BackgroundCollection(directory: folder)
    precondition(oldSchedule.status(.codex, now: Date()) == Self.approvalMessage)
    precondition(oldSchedule.interval(.codex) == 15 && oldSchedule.approved(.codex, current: initial) == nil)
    saved.settings[QuotaSource.codex.id]?.tool = initial
    precondition(saved.approved(.codex, current: initial) != nil)
    try FileManager.default.moveItem(at: cli, to: folder.appendingPathComponent("old-cli"))
    try Data("replacement".utf8).write(to: cli)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
    let replacement = ApprovedTool.resolve(cli, explicitSelection: true)!
    precondition(initial.canonical == replacement.canonical && initial.identity != replacement.identity)
    precondition(saved.approved(.codex, current: replacement) == nil)
    saved.configure(.codex, enabled: true, minutes: 10)
    let changedInterval = BackgroundCollection(directory: folder)
    precondition(changedInterval.interval(.codex) == 10)
    precondition(changedInterval.approved(.codex, current: replacement) == nil)
    precondition(changedInterval.approved(.codex, current: initial) == initial)
    let command = folder.appendingPathComponent("fixture")
    let one = folder.appendingPathComponent("one")
    let two = folder.appendingPathComponent("two")
    try Data().write(to: one)
    try Data().write(to: two)
    try FileManager.default.createSymbolicLink(at: command, withDestinationURL: one)
    for target in [one, two] {
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
    }
    let pinned = ApprovedTool.resolve(command, explicitSelection: true)!
    saved.settings[QuotaSource.codex.id]?.tool = pinned
    let permit = saved.begin(.codex, approved: pinned)!
    var launches = 0
    try permit.launching(command, executable: command) { launches += 1 }
    try FileManager.default.removeItem(at: command)
    try FileManager.default.createSymbolicLink(at: command, withDestinationURL: two)
    _ = try? permit.launching(command, executable: command) { launches += 1 }
    saved.changed(.codex)
    precondition(!saved.enabled(.codex) && permit.cancelled && launches == 1)
    precondition(!saved.finish(.codex, permit, usage: reading, error: ""))
    let revoked = QuotaReadPermit()
    revoked.cancel()
    _ = try? revoked.launching(command, executable: command) { launches += 1 }
    precondition(launches == 1 && (try? revoked.check()) == nil)
    let running = QuotaReadPermit()
    let child = try QuotaProcess(URL(fileURLWithPath: "/bin/cat"), [], timeout: 2, permit: running)
    defer { child.stop() }
    running.cancel()
    do {
      _ = try child.next()
      preconditionFailure("Revoked helper read continued")
    } catch is CancellationError {}
    let config = folder.appendingPathComponent("collection.json")
    saved.configure(.claude, enabled: true, minutes: 5)
    let inflight = saved.begin(.claude)!
    let previous = folder.appendingPathComponent("prior")
    try FileManager.default.moveItem(at: config, to: previous)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    saved.configure(.claude, enabled: false, minutes: 5)
    precondition(inflight.cancelled && !saved.enabled(.claude) && saved.unsavedStop)
    precondition(!saved.finish(.claude, inflight, usage: reading, error: ""))
    try FileManager.default.removeItem(at: config)
    try FileManager.default.moveItem(at: previous, to: config)
    saved.retryStop()
    precondition(!saved.unsavedStop && saved.dueSources(at: wake).isEmpty)
    precondition(!BackgroundCollection(directory: folder).enabled(.claude))
    let value = try DuetPanelReader.weekly(["All models, Details: 0%", "Used 19% of your daily limit."])
    precondition(value == 0)
    let documented = try DuetPanelReader.weekly(["You’ve used 71% of your weekly limit."])
    precondition(documented == 71)
    for values in [["All models 120%"], ["All models 22%", "All models 32%"], ["Used 21% of daily limit"],
                   ["All models 30% of your daily limit"], ["All models 40% remaining"],
                   ["All models 40%, daily"], ["All models 120%", "All models 42%"],
                   ["All models 11% of your weekly limit remaining"],
                   ["All models 60%", "You have used 14.5% of your weekly limit."],
                   ["All models 60%", String(repeating: "x", count: 4096)]] {
      precondition((try? DuetPanelReader.weekly(values)) == nil)
    }
    let now = Date()
    var fresh = PanelFreshness()
    _ = try fresh.accept(30, now: now)
    let unchanged = try fresh.accept(30, now: now.addingTimeInterval(300))
    precondition(unchanged.observedAt == now)
    precondition((try? fresh.accept(30, now: now.addingTimeInterval(900))) == nil)
    try Data("bad".utf8).write(to: folder.appendingPathComponent("collection.json"))
    precondition(!BackgroundCollection(directory: folder).valid)
    print("Collection passed opt-in, timing, profile persistence, late result and synthetic Duet checks.")
  }
}
#endif

extension BackgroundCollection {
  @MainActor static func retryPendingOptOut() -> Bool {
    shared.retryStop()
    return shared.unsavedStop
  }
}
