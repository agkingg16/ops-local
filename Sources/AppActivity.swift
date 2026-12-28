import AppKit
import SwiftUI
import UniformTypeIdentifiers

// A profile holds only opted-in bundle IDs and their hourly seconds. No
// application locations, unselected IDs, window data or raw samples persist.
private struct ActivityHistory: Codable, Equatable {
  var enabled = false
  var interval = 15
  var seconds: [String: [Int: Int]] = [:]
  static let maxApps = 32
  static let lifetime = 30 * 86400

  static func validID(_ id: String) -> Bool {
    (1...180).contains(id.utf8.count) && !id.hasPrefix(".") && !id.hasSuffix(".")
      && !id.contains("..") && id.utf8.allSatisfy {
      (48...57).contains($0) || (65...90).contains($0) ||
      (97...122).contains($0) || $0 == 45 || $0 == 46
    }
  }

  var valid: Bool {
    guard [5, 15, 30].contains(interval), seconds.count <= Self.maxApps,
          !enabled || !seconds.isEmpty else { return false }
    var perHour: [Int: Int] = [:]
    for (app, hours) in seconds {
      guard Self.validID(app), hours.count <= 750 else { return false }
      for (hour, n) in hours {
        guard (0...253402300799).contains(hour), hour % 60 == 0, (1...3600).contains(n) else { return false }
        perHour[hour, default: 0] += n
        if perHour[hour, default: 0] > 3600 { return false }
      }
    }
    return true
  }

  mutating func prune(now: Date) {
    // A clock rollback can make valid saved hours appear to be in the
    // future. Keep those buckets until normal expiry or explicit removal.
    let cutoff = now.timeIntervalSince1970 - Double(Self.lifetime)
    for key in seconds.keys {
      seconds[key] = seconds[key]?.filter { Double($0.key) >= cutoff }
    }
  }

  var latestBucket: Date? {
    seconds.values.compactMap { $0.keys.max() }.max().map { Date(timeIntervalSince1970: Double($0)) }
  }

  func totals(from: Date, to: Date) -> [String: Int] {
    guard from < to else { return [:] }
    return seconds.mapValues { hours in
      hours.reduce(0) { sum, item in
        let start = Date(timeIntervalSince1970: Double(item.key))
        return sum + ((from <= start && start < to) ? item.value : 0)
      }
    }.filter { $0.value > 0 }
  }

  mutating func record(app: String, start: Date, seconds duration: Int) -> Bool {
    guard enabled, seconds[app] != nil, (1...45).contains(duration),
          let hour = Calendar.current.dateInterval(of: .hour, for: start) else { return false }
    var added = false
    let first = min(duration, max(0, Int(ceil(hour.end.timeIntervalSince(start)))))
    for (boundary, amount) in [(hour.start, first), (hour.end, duration - first)] where amount > 0 {
      let stamp = Int(boundary.timeIntervalSince1970)
      let available = 3600 - seconds.values.reduce(0) { $0 + ($1[stamp] ?? 0) }
      if available > 0 {
        seconds[app]?[stamp, default: 0] += min(amount, available)
        added = true
      }
    }
    return added
  }

  static func load(_ file: URL) throws -> Self {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return Self() }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    var s = stat()
    guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
          s.st_mode & S_IFMT == S_IFREG, s.st_mode & 0o077 == 0, (1...1_048_576).contains(s.st_size),
          let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(s.st_size)),
          data.count == s.st_size else { throw CocoaError(.fileReadCorruptFile) }
    let history = try JSONDecoder().decode(Self.self, from: data)
    guard history.valid else { throw CocoaError(.fileReadCorruptFile) }
    return history
  }

  func write(_ file: URL) throws {
    guard valid else { throw CocoaError(.fileWriteUnknown) }
    // The app sets umask 077 and holds an exclusive profile lock.
    try JSONEncoder().encode(self).write(to: file, options: .atomic)
  }
}

private struct ActivitySampler {
  private var last: (app: String, at: Date, uptime: TimeInterval, idle: Double)?
  mutating func reset() { last = nil }

  mutating func sample(_ history: inout ActivityHistory, app: String?, idle: Double,
                       now: Date, uptime: TimeInterval) -> Bool {
    guard history.enabled, let app, history.seconds[app] != nil,
          (0..<60).contains(idle), uptime.isFinite, uptime >= 0,
          (0...253402300799).contains(now.timeIntervalSince1970) else { reset(); return false }
    let prior = last
    last = (app, now, uptime, idle)
    guard let prior, prior.app == app else { return false }
    let elapsed = uptime - prior.uptime
    guard elapsed >= 1, elapsed <= Double(history.interval) * 1.3,
          abs(now.timeIntervalSince(prior.at) - elapsed) < 0.5 else { return false }
    // A user can return from idle between ticks. Never bridge a possible
    // idle gap, even when both endpoint samples are below the idle cutoff.
    guard prior.idle + elapsed < 60 else { return false }
    // Round the endpoints once so timer jitter cannot accumulate a second
    // per tick or cause a fractional sample to straddle the wrong bucket.
    let start = prior.at.timeIntervalSince1970.rounded()
    let end = now.timeIntervalSince1970.rounded()
    guard end > start else { return false }
    return history.record(app: app, start: Date(timeIntervalSince1970: start), seconds: Int(end - start))
  }
}

@MainActor private final class ActivityModel: NSObject, ObservableObject {
  @Published private(set) var history = ActivityHistory()
  @Published private(set) var warning = ""
  @Published private(set) var needsRetry = false
  @Published private(set) var unreadable = false
  @Published private(set) var checked: Date?
  @Published private(set) var clockHold = false
  private var latestBucket: Date?
  private var counted = false
  private let file: URL
  private var sampler = ActivitySampler()
  private var timer: Timer?
  private var dirty = false
  fileprivate private(set) var preparingQuit = false
  private var generation = 0
  private var lastWrite = Date.distantPast
  private var blocks = Set<Notification.Name>()

  init(profile: URL) {
    file = profile.appendingPathComponent("app-activity.json")
    super.init()
    // Pausing removes the sampling observers. Keep this one through logout
    // so even a failed reset has a chance to persist before the next launch.
    NotificationCenter.default.addObserver(self, selector: #selector(terminating(_:)),
      name: NSApplication.willTerminateNotification, object: nil)
    do {
      history = try ActivityHistory.load(file)
      let original = history
      history.prune(now: Date())
      latestBucket = history.latestBucket
      clockHold = history.enabled && (latestBucket ?? .distantPast) > Date()
      if history != original { save(history) }
      observe()
    } catch {
      unreadable = true
      warning = "Couldn’t read private activity settings. Sampling is off. Reset to start over."
    }
  }

  func health(at now: Date) -> String {
    if needsRetry { return "Paused · retry saving settings" }
    if unreadable { return "Settings unreadable · off" }
    guard history.enabled else { return history.seconds.isEmpty ? "Off" : "Paused" }
    if clockHold { return "Suspended · check Mac date" }
    guard blocks.isEmpty else { return "Suspended" }
    guard let checked else { return "Waiting for first check" }
    guard (0...Double(history.interval) * 1.3).contains(now.timeIntervalSince(checked))
      else { return "Stale · check delayed" }
    return counted ? "Last check added time" : "Last check added no time"
  }

  fileprivate func markCheck(at now: Date, counted: Bool) {
    self.counted = counted
    checked = now
  }

  func retryPaused() {
    guard needsRetry, !history.enabled else { return }
    save(history)
  }

  private func save(_ next: ActivityHistory) {
    defer { NotificationCenter.default.post(name: Notification.Name("opsLocalActivityChanged"), object: nil) }
    latestBucket = next.latestBucket
    clockHold = next.enabled && (latestBucket ?? .distantPast) > Date()
    do {
      try next.write(file)
      needsRetry = false
      history = next
      dirty = false
      lastWrite = Date()
      unreadable = false
      warning = ""
    } catch {
      // Forget in-memory rows immediately, even if disk persistence fails.
      history = next
      history.enabled = false
      clockHold = false
      needsRetry = true
      dirty = false
      stop()
      warning = "Couldn’t save changes. Sampling stopped for this session. Previous settings may resume at launch."
    }
  }

  func configure(_ change: (inout ActivityHistory) -> Void) {
    var copy = history
    change(&copy)
    if copy.seconds.isEmpty { copy.enabled = false }
    copy.prune(now: Date())
    stop()
    save(copy)
    observe()
  }

  func choose() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.applicationBundle]
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.message = "Choose one app to include by bundle identifier. All copies with that ID count."
    panel.prompt = "Include app"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard url.isFileURL, (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
          let id = Bundle(url: url)?.bundleIdentifier, ActivityHistory.validID(id) else {
      warning = "Choose a local app with a valid bundle identifier."
      return
    }
    if history.seconds[id] != nil { warning = "This app is already included."; return }
    configure { $0.seconds[id] = [:] }
  }

  private func stop() {
    generation += 1
    timer?.invalidate()
    timer = nil
    blocks.removeAll()
    sampler.reset()
    checked = nil
    #if !OPS_TEST
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    #endif
  }

  // macOS can omit the optional lock indicator while unlocked. Require a
  // logged-in console session and independently reject nonregular foregrounds.
  static func active(_ info: [String: Any]?) -> Bool {
    guard let info, info["kCGSSessionOnConsoleKey"] as? Bool == true,
          info["kCGSessionLoginDoneKey"] as? Bool == true else { return false }
    let key = "CGSSessionScreenIsLocked"
    return info[key] == nil || info[key] as? Bool == false
  }

  private func observe() {
    #if !OPS_TEST
    guard history.enabled, timer == nil else { return }
    let center = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
      NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
      NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
      NSWorkspace.didActivateApplicationNotification, NSWorkspace.didDeactivateApplicationNotification] {
      center.addObserver(self, selector: #selector(transition(_:)), name: name, object: nil)
    }
    let token = generation
    let timer = Timer(timeInterval: Double(history.interval), repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.generation == token else { return }
        self.sample()
      }
    }
    timer.tolerance = Double(history.interval) / 10
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    #endif
  }

  // Scan the buckets only on a backwards jump or a save, never on each tick.
  fileprivate func clockAllowsSample(at now: Date) -> Bool {
    if let checked, now < checked {
      latestBucket = history.latestBucket
      self.checked = nil
      sampler.reset()
    }
    if let latestBucket, now < latestBucket {
      if !clockHold { clockHold = true }
      sampler.reset()
      return false
    }
    if clockHold { clockHold = false }
    return true
  }

  // Common-mode timers can fire during modal quit alerts. Keep workspace
  // transitions registered, but never count time across the prompt.
  func prepareToQuit() {
    preparingQuit = true
    sampler.reset()
    if dirty { save(history) }
    retryPaused()
  }

  func cancelQuit() {
    preparingQuit = false
    sampler.reset()
  }

  #if OPS_TEST
  func markDirtyForTest() { dirty = true }
  #endif

  @objc fileprivate func terminating(_ notification: Notification) {
    if dirty { save(history) }
    retryPaused()
  }

  #if !OPS_TEST
  private func flush() { if dirty { save(history) } }

  @objc private func transition(_ notification: Notification) {
    sampler.reset()
    switch notification.name {
    case NSWorkspace.didWakeNotification: blocks.remove(NSWorkspace.willSleepNotification)
    case NSWorkspace.screensDidWakeNotification: blocks.remove(NSWorkspace.screensDidSleepNotification)
    case NSWorkspace.sessionDidBecomeActiveNotification: blocks.remove(NSWorkspace.sessionDidResignActiveNotification)
    case NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
         NSWorkspace.sessionDidResignActiveNotification:
      blocks.insert(notification.name)
      flush()
    default: break
    }
  }

  private func sample() {
    guard !preparingQuit, history.enabled, blocks.isEmpty else { sampler.reset(); return }
    let now = Date()
    guard clockAllowsSample(at: now) else { return }
    var added = false
    if Self.active(CGSessionCopyCurrentDictionary() as? [String: Any]),
       let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
       app.isActive, !app.isHidden, !app.isTerminated, let id = app.bundleIdentifier,
       history.seconds[id] != nil, let anyInput = CGEventType(rawValue: ~UInt32(0)) {
      // A scalar duration only. No event tap, monitors or input records.
      let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
      if sampler.sample(&history, app: id, idle: idle, now: now, uptime: ProcessInfo.processInfo.systemUptime) {
        dirty = true
        added = true
      }
    } else { sampler.reset() }
    markCheck(at: now, counted: added)
    if abs(now.timeIntervalSince(lastWrite)) >= 60 {
      let old = history
      history.prune(now: now)
      if history != old { dirty = true }
      flush()
      lastWrite = now
    }
  }
  #endif
}

private struct ActivityPanel: View {
  @ObservedObject var model: ActivityModel
  @State private var days = 1
  @State private var removing: String?
  @State private var clear = false

  private func duration(_ s: Int) -> String {
    if s == 0 { return "No samples" }
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s" }
    return "\(s / 3600)h \((s / 60) % 60)m"
  }

  var body: some View {
    let history = model.history
    let now = Date()
    let start = Calendar.current.date(byAdding: .day, value: 1 - days,
      to: Calendar.current.startOfDay(for: now)) ?? now
    let totals = history.totals(from: start, to: now)
    let all = totals.values.reduce(0,+)
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Label("App activity", systemImage: "rectangle.on.rectangle").font(.title2.bold())
        Spacer()
        Button(history.enabled ? "Pause" : "Start sampling") {
          model.configure { $0.enabled.toggle() }
        }.buttonStyle(.borderedProminent).disabled(history.seconds.isEmpty || model.unreadable)
      }
      Text("Estimate foreground time while Ops Local is open. This profile keeps selected app IDs and up to 30 days of hourly totals. No window titles, URLs or keystrokes.")
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Picker("Sample every", selection: Binding(get: { history.interval },
          set: { n in model.configure { $0.interval = n } })) {
          ForEach([5, 15, 30], id: \.self) { Text("\($0) seconds").tag($0) }
        }.fixedSize().disabled(model.unreadable)
        Spacer()
        if history.enabled {
          if let at = model.checked {
            Text("Last check \(at.formatted(date: .omitted, time: .standard))")
          } else { Text("Waiting for first sample") }
        } else { Text("Sampling off") }
      }
      if model.clockHold {
        Text("Sampling suspended. Check your Mac’s date and time. Sampling resumes when the clock reaches the latest saved hour.")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.orange) }
      if model.needsRetry { Button("Retry saving paused settings") { model.retryPaused() } }
      Divider()
      HStack {
        Text(duration(all)).font(.title.bold()).monospacedDigit()
        Spacer()
        Picker("Period", selection: $days) {
          Text("Today").tag(1)
          Text("7 days").tag(7)
          Text("30 days").tag(30)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 240)
      }
      if history.seconds.isEmpty {
        ContentUnavailableView("Choose your first app", systemImage: "app.badge.plus",
          description: Text("Choose an app, then start sampling. All copies sharing its bundle ID count."))
      } else {
        rows(history, totals: totals, all: all)
      }
      Text("Only consecutive active checks count. Switches, gaps, sleep and 60 seconds of inactivity can leave time uncounted. Short visits may be missed.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Choose app…") { model.choose() }
          .disabled(model.unreadable || history.seconds.count >= ActivityHistory.maxApps)
        Text("\(history.seconds.count) of \(ActivityHistory.maxApps) selected").foregroundStyle(.secondary)
        Spacer()
        Button("Reset activity…") { clear = true }.disabled(!model.unreadable && history.seconds.isEmpty)
      }
    }
    .padding(22)
    .alert("Reset app activity?", isPresented: $clear) {
      Button("Cancel", role: .cancel) { }
      Button("Stop and clear all", role: .destructive) { model.configure { $0 = ActivityHistory() } }
    } message: { Text("Stop sampling, forget selected apps and erase all app totals for this profile.") }
    .alert("Remove app?", isPresented: Binding(get: { removing != nil },
      set: { if !$0 { removing = nil } }), presenting: removing) { id in
      Button("Cancel", role: .cancel) { }
      Button("Remove and clear", role: .destructive) { model.configure { $0.seconds[id] = nil } }
    } message: { id in Text("Erase all sampled time for \(id) and stop including this app.") }
  }

  private func rows(_ history: ActivityHistory, totals: [String: Int], all: Int) -> some View {
    let keys = history.seconds.keys.sorted(by: {
      let a = totals[$0, default: 0], b = totals[$1, default: 0]
      return a == b ? $0 < $1 : a > b
    })
    return List(keys, id: \.self) { id in
      HStack {
        VStack(alignment: .leading) {
          Text(id).lineLimit(1).truncationMode(.middle).help(id)
          ProgressView(value: Double(totals[id, default: 0]), total: Double(max(1, all))).labelsHidden()
            .accessibilityLabel("Share of sampled time")
        }
        Text(duration(totals[id, default: 0])).monospacedDigit().frame(width: 112, alignment: .trailing)
        Button { removing = id } label: { Image(systemName: "minus.circle") }
          .buttonStyle(.borderless).accessibilityLabel("Remove \(id) and clear its time")
      }.padding(.vertical, 4)
    }.listStyle(.inset)
  }
}

@MainActor enum AppActivity {
  private static var model: ActivityModel?
  private static var window: NSWindow?

  static func start() {
    if model == nil { model = ActivityModel(profile: liveState) }
  }

  static func healthSummary() -> String {
    model?.health(at: Date()) ?? "Not started"
  }

  // Hour buckets are assigned by their local start in the half-open range.
  static func summary(from: Date, to: Date) -> (seconds: Int, apps: Int)? {
    guard let model, model.history.enabled else { return nil }
    let totals = model.history.totals(from: from, to: min(to, Date()))
    guard !totals.isEmpty else { return nil }
    return (totals.values.reduce(0,+), totals.count)
  }

  static func show() {
    start()
    guard let model else { return }
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 590),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "App activity · \($0)" } ?? "App activity · Ops Local"
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: ActivityPanel(model: model))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 580, height: 550)
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  #if OPS_TEST
  static func test() {
    let id = "com.example.writer"
    var history = ActivityHistory()
    var sampler = ActivitySampler()
    let boundary = Calendar.current.dateInterval(of: .hour, for: Date())!.start
    func check(_ n: Double, app: String? = "com.example.writer", idle: Double = 0, drift: Double = 0) -> Bool {
      sampler.sample(&history, app: app, idle: idle,
        now: boundary.addingTimeInterval(n + drift), uptime: n + 120)
    }
    precondition(!check(-22))
    history.seconds[id] = [:]
    precondition(!check(-21))
    history.enabled = true
    precondition(!check(-10) && check(5))
    precondition(history.totals(from: boundary.addingTimeInterval(-3600), to: boundary)[id] == 10)
    precondition(history.totals(from: boundary, to: boundary.addingTimeInterval(3600))[id] == 5)
    precondition(!check(20, idle: 60) && !check(35))
    precondition(!check(50, app: "com.example.unselected") && !check(65))
    precondition(!check(95) && !check(110, drift: -90))
    precondition(!check(125, idle: .nan) && !check(140, app: nil))
    precondition(history.seconds.count == 1 && history.valid)
    sampler.reset()
    precondition(!check(155))
    let beforeIdleChecks = history
    precondition(check(170, idle: 55))
    precondition(!check(185, idle: 2))  // possible interval beyond 60s idle
    precondition(check(200, idle: 3))
    precondition(!check(215, idle: -1) && !check(230, idle: .infinity))
    precondition(!check(245, drift: .nan) && !check(260))
    precondition(!ActivityHistory.validID("..") && !ActivityHistory.validID("foo..bar"))
    var invalidHour = history
    invalidHour.seconds[id] = [1: 10]
    precondition(!invalidHour.valid)
    sampler.reset()
    history.seconds[id] = [:]
    precondition(!check(-14.25) && check(0.4) && check(15.05))
    precondition(history.totals(from: .distantPast, to: boundary)[id] == 14)
    precondition(history.totals(from: boundary, to: .distantFuture)[id] == 15)
    precondition(check(30, idle: 45) && !check(45, idle: 0))
    history.seconds[id] = [Int(boundary.timeIntervalSince1970): 3600]
    precondition(!check(60))
    history = beforeIdleChecks
    var session = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true]
    precondition(!ActivityModel.active(nil) && ActivityModel.active(session))
    session["CGSSessionScreenIsLocked"] = true
    precondition(!ActivityModel.active(session))
    session["CGSSessionScreenIsLocked"] = false
    session["kCGSSessionOnConsoleKey"] = false
    precondition(!ActivityModel.active(session))

    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: temp) }
      let file = temp.appendingPathComponent("app-activity.json")
      try history.write(file)
      let loaded = try ActivityHistory.load(file)
      precondition(loaded == history)
      let encoded = try String(contentsOf: file, encoding: .utf8)
      precondition(!encoded.contains("unselected") && !encoded.contains("/") && !encoded.contains("idle"))
      let original = model
      defer { model = original }
      let example = ActivityModel(profile: temp)
      model = example
      precondition(healthSummary() == "Waiting for first check")
      example.markDirtyForTest()
      precondition(!retryPendingOptOut() && example.preparingQuit)
      cancelQuit()
      precondition(!example.preparingQuit && example.history.enabled)
      example.markCheck(at: boundary, counted: false)
      precondition(example.health(at: boundary) == "Last check added no time")
      example.markCheck(at: boundary, counted: true)
      precondition(example.health(at: boundary) == "Last check added time")
      precondition(example.health(at: boundary.addingTimeInterval(20)).hasPrefix("Stale"))
      precondition(example.health(at: boundary.addingTimeInterval(-1)).hasPrefix("Stale"))
      precondition(summary(from: boundary, to: boundary.addingTimeInterval(1))?.seconds == 5)
      example.configure { $0.enabled = false }
      precondition(healthSummary() == "Paused")
      precondition(summary(from: .distantPast, to: .distantFuture) == nil)
      example.configure { $0.seconds[id] = nil }
      let reset = try ActivityHistory.load(file)
      precondition(reset == ActivityHistory() && healthSummary() == "Off")
      // Simulate a rollback across two saved hours, including launch while
      // paused, a settings change, recovery and explicit deletion.
      let future = boundary.addingTimeInterval(7200)
      var shifted = history
      shifted.enabled = false
      shifted.seconds[id]?[Int(future.timeIntervalSince1970)] = 25
      try shifted.write(file)
      let rollback = ActivityModel(profile: temp)
      model = rollback
      precondition(rollback.history == shifted)
      rollback.configure { $0.enabled = true }
      let persisted = try ActivityHistory.load(file)
      precondition(persisted.seconds == shifted.seconds && rollback.clockHold)
      precondition(!rollback.clockAllowsSample(at: boundary))
      precondition(summary(from: future, to: .distantFuture) == nil)
      precondition(rollback.clockAllowsSample(at: future) && !rollback.clockHold)
      precondition(rollback.history.totals(from: future, to: future.addingTimeInterval(1))[id] == 25)
      rollback.markCheck(at: future, counted: false)
      precondition(!rollback.clockAllowsSample(at: boundary) && rollback.checked == nil)
      rollback.configure { $0.seconds[id] = nil }
      let cleared = try ActivityHistory.load(file)
      precondition(cleared.seconds.isEmpty && !rollback.clockHold)
      model = example
      let invalid = ActivityHistory(enabled: true, interval: 0)
      try JSONEncoder().encode(invalid).write(to: file, options: .atomic)
      let rejected = ActivityModel(profile: temp)
      precondition(!rejected.history.enabled && rejected.unreadable)
      precondition(rejected.health(at: boundary).contains("unreadable"))
      try FileManager.default.removeItem(at: file)
      try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
      example.markDirtyForTest()
      precondition(retryPendingOptOut() && example.preparingQuit)
      cancelQuit()
      precondition(!example.preparingQuit && example.needsRetry)
      example.configure { $0.seconds[id] = [:]; $0.enabled = true }
      precondition(!example.history.enabled && !example.warning.isEmpty)
      example.configure { $0 = ActivityHistory() }
      precondition(example.history.seconds.isEmpty && !example.history.enabled)
      precondition(example.needsRetry && healthSummary().contains("retry"))
      try FileManager.default.removeItem(at: file)
      try history.write(file)
      example.terminating(Notification(name: NSApplication.willTerminateNotification))
      let retried = try ActivityHistory.load(file)
      precondition(!example.needsRetry && retried == ActivityHistory())
      history.prune(now: boundary.addingTimeInterval(Double(ActivityHistory.lifetime + 1)))
      precondition(history.seconds[id]?.isEmpty == true)
      print("App activity passed opt-in, allowlist, gaps, lock, idle, hourly split, storage, pause, clear and retention tests.")
    } catch { preconditionFailure("App activity fixture failed.") }
  }
  #endif
}

extension AppActivity {
  @MainActor static func retryPendingOptOut() -> Bool {
    model?.prepareToQuit()
    return model?.needsRetry == true
  }

  static func cancelQuit() { model?.cancelQuit() }
}
