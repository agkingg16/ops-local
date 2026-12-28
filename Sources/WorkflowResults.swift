import AppKit
import Darwin
import SwiftUI

// One flat UTF-8 object per *.ops-result.json. The four keys may appear in any
// order. Use a distinct short run ID for each job. Write a temporary file, then
// rename it when complete. Only the most recent scan is held in memory.
private struct WorkflowRun: Decodable, Identifiable, Sendable {
  enum Kind: String, Decodable { case build, test, automation }
  enum Outcome: String, Decodable { case passed, failed, partial, unknown }
  let run: String
  let kind: Kind
  let outcome: Outcome
  let finished_at: Int64
  var id: String { run }
  var finished: Date { Date(timeIntervalSince1970: Double(finished_at)) }

  // Reject escapes, duplicate keys, nested data and extra fields (including
  // logs). The decoder then requires every key exactly once, with its type.
  private static let syntax: NSRegularExpression = {
    let pair = #""[a-z_]{1,16}"\s*:\s*(?:"[A-Za-z0-9_-]{1,48}"|[1-9][0-9]{0,10})"#
    return try! NSRegularExpression(pattern: #"\A\s*\{\s*"# + pair + #"(?:\s*,\s*"# + pair + #"){3}\s*\}\s*\z"#)
  }()
  static func parse(_ data: Data, now: Date) -> Self? {
    guard data.count <= 2048, let text = String(data: data, encoding: .utf8),
      syntax.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
      let value = try? JSONDecoder().decode(Self.self, from: data), value.finished <= now
    else { return nil }
    return value
  }
}

struct WorkflowCoverage: Sendable {
  let passed, failed, unknown, rejected: Int
  var dated: Int { passed + failed + unknown }
}

private struct WorkflowScan: Sendable {
  let runs: [WorkflowRun]
  let rejected: Int
  let checked: Date
  func coverage(from: Date, to: Date) -> WorkflowCoverage? {
    guard from < to else { return nil }
    var passed = 0, failed = 0, unknown = 0
    for run in runs where from <= run.finished && run.finished < to {
      switch run.outcome {
      case .passed: passed += 1
      case .failed: failed += 1
      case .partial, .unknown: unknown += 1
      }
    }
    guard passed + failed + unknown + rejected > 0 else { return nil }
    return WorkflowCoverage(passed: passed, failed: failed, unknown: unknown, rejected: rejected)
  }

  func summary(from: Date, to: Date) -> (passed: Int, failed: Int, unknown: Int)? {
    // Timeline uses the third field only to flag incomplete coverage.
    guard let counts = coverage(from: from, to: to), counts.dated > 0 else { return nil }
    return (counts.passed, counts.failed, counts.unknown + counts.rejected)
  }
}

private enum WorkflowError: Error { case folder, limit, invalid }

private struct WorkflowFolder: Codable, Sendable {
  let path: String
  let device: dev_t
  let inode: ino_t
  var active = true
  var minutes = 5
  static let intervals = [1, 5, 15, 30, 60]
  private static let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC

  private static func directory(_ path: String) throws -> (Int32, stat) {
    guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0), path.utf8.count <= 4096,
      path != FileManager.default.homeDirectoryForCurrentUser.path,
      !path.contains("//"), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    else { throw WorkflowError.folder }
    let fd = open(path, flags | O_DIRECTORY)
    guard fd >= 0 else { throw WorkflowError.folder }
    var info = stat(), volume = statfs()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
      info.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(fd, &volume) == 0,
      volume.f_flags & UInt32(MNT_LOCAL) != 0
    else { close(fd); throw WorkflowError.folder }
    return (fd, info)
  }

  init(_ url: URL) throws {
    guard url.isFileURL else { throw WorkflowError.folder }
    let (fd, info) = try Self.directory(url.path)
    close(fd)
    path = url.path
    device = info.st_dev
    inode = info.st_ino
  }

  static func read(_ fd: Int32, limit: Int, privateFile: Bool = false) throws -> Data {
    guard fd >= 0 else { throw WorkflowError.invalid }
    defer { close(fd) }
    var info = stat(), end = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
      info.st_mode & (privateFile ? 0o077 : 0o022) == 0, info.st_nlink == 1,
      info.st_flags & UInt32(SF_DATALESS) == 0, (1...limit).contains(Int(info.st_size)),
      let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit),
      data.count == info.st_size, fstat(fd, &end) == 0, end.st_size == info.st_size,
      end.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
      end.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
    else { throw WorkflowError.invalid }
    return data
  }

  func scan(now: Date) throws -> WorkflowScan {
    let (fd, info) = try Self.directory(path)
    guard device == info.st_dev, inode == info.st_ino, let stream = fdopendir(fd)
    else { close(fd); throw WorkflowError.folder }
    defer { closedir(stream) }
    var entries = 0, matched = 0, rejected = 0
    var unique: [String: WorkflowRun] = [:]
    var conflicts = Set<String>()
    let deadline = ContinuousClock.now + .seconds(4)
    while true {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw WorkflowError.folder }
      errno = 0
      guard let entry = readdir(stream) else {
        guard errno == 0 else { throw WorkflowError.folder }
        break
      }
      entries += 1
      guard entries <= 1026 else { throw WorkflowError.limit }
      let length = Int(entry.pointee.d_namlen)
      let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
      guard let name, !name.hasPrefix("."), name.hasSuffix(".ops-result.json") else { continue }
      var item = stat()
      guard fstatat(fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else { rejected += 1; continue }
      if item.st_mode & S_IFMT == S_IFLNK || item.st_mode & S_IFMT == S_IFDIR { continue }
      matched += 1
      guard matched <= 256 else { throw WorkflowError.limit }
      guard item.st_mode & S_IFMT == S_IFREG, item.st_flags & UInt32(SF_DATALESS) == 0,
        let data = try? Self.read(openat(fd, name, Self.flags), limit: 2048),
        let run = WorkflowRun.parse(data, now: now)
      else { rejected += 1; continue }
      if conflicts.contains(run.id) { continue }
      if unique.removeValue(forKey: run.id) != nil {
        conflicts.insert(run.id)
      } else { unique[run.id] = run }
    }
    let runs = unique.values.sorted { $0.finished == $1.finished ? $0.id < $1.id : $0.finished > $1.finished }
    return WorkflowScan(runs: runs, rejected: rejected + conflicts.count, checked: now)
  }
}


@MainActor final class WorkflowResults: NSObject, ObservableObject {
  private static var started = false
  private static let shared = WorkflowResults(profile: liveState)
  private var unreadable = false
  private let config: URL
  private var panel: NSWindow?
  private var timer: Timer?
  private var expiry: Timer?
  private var worker: Task<WorkflowScan, Error>?
  private var revision = 0
  @Published fileprivate private(set) var folder: WorkflowFolder?
  @Published fileprivate private(set) var scan: WorkflowScan?
  @Published fileprivate private(set) var expired = false
  @Published fileprivate private(set) var busy = false
  @Published fileprivate private(set) var warning = ""
  @Published fileprivate private(set) var needsRetry = false
  @Published fileprivate private(set) var saveError = ""

  private init(profile: URL) {
    config = profile.appendingPathComponent("workflow-results.json")
    super.init()
    NotificationCenter.default.addObserver(self, selector: #selector(terminating(_:)),
      name: NSApplication.willTerminateNotification, object: nil)
    let fd = open(config.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    do {
      let data = try WorkflowFolder.read(fd, limit: 16384, privateFile: true)
      let value = try JSONDecoder().decode(WorkflowFolder.self, from: data)
      guard WorkflowFolder.intervals.contains(value.minutes) else { throw WorkflowError.invalid }
      folder = value
    } catch {
      unreadable = true
      saveError = "Couldn’t read workflow settings. Checks are off. Clear the settings or choose a folder again."
    }
  }

  static func start() {
    started = true
    shared.schedule()
  }

  static func healthSummary() -> String {
    started ? shared.health(at: Date()) : "Not started"
  }

  private func health(at now: Date) -> String {
    if needsRetry { return "Stopped · retry saving settings" }
    if unreadable { return "Settings unreadable · off" }
    guard let folder else { return "Off" }
    guard folder.active else { return "Paused" }
    if busy { return "Checking…" }
    if !warning.isEmpty { return "Check failed" }
    if expired { return "Stale · check delayed" }
    guard scan != nil else { return "Waiting for first check" }
    guard let current = current(at: now) else { return "Stale · check delayed" }
    if current.rejected > 0 || current.runs.contains(where: { $0.outcome == .partial || $0.outcome == .unknown }) {
      return "Partial · unresolved results"
    }
    if current.runs.count == 1 { return "Checked · 1 result" }
    return current.runs.isEmpty ? "Checked · no results" : "Checked · \(current.runs.count) results"
  }

  static func coverage(from: Date, to: Date) -> WorkflowCoverage? {
    shared.current(at: Date())?.coverage(from: from, to: to)
  }

  static func summary(from: Date, to: Date) -> (passed: Int, failed: Int, unknown: Int)? {
    shared.current(at: Date())?.summary(from: from, to: to)
  }

  fileprivate func current(at now: Date) -> WorkflowScan? {
    guard let folder, folder.active, let scan, scan.checked <= now,
      now.timeIntervalSince(scan.checked) < Double(folder.minutes * 60)
    else { return nil }
    return scan
  }

  // Derived views cache aggregates. Withdraw the scan at its own deadline
  // even if the next check is delayed, in progress, or interrupted by sleep.
  private func expireIfNeeded(at now: Date) {
    guard scan != nil, current(at: now) == nil else { return }
    expiry?.invalidate()
    expiry = nil
    expired = true
    scan = nil
    NotificationCenter.default.post(name: Notification.Name("opsLocalActivityChanged"), object: nil)
  }

  @objc private func timeChanged(_ note: Notification) {
    expireIfNeeded(at: Date())
    if scan != nil { scheduleExpiry() }
  }

  private func scheduleExpiry() {
    expiry?.invalidate()
    expiry = nil
    guard let folder, folder.active, let scan else { return }
    let deadline = scan.checked.addingTimeInterval(Double(folder.minutes * 60))
    let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.expireIfNeeded(at: Date()) }
    }
    expiry = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func stop() {
    revision += 1
    timer?.invalidate()
    timer = nil
    expiry?.invalidate()
    expiry = nil
    expired = false
    #if !OPS_TEST
    NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
    NotificationCenter.default.removeObserver(self, name: .NSSystemClockDidChange, object: nil)
    #endif
    worker?.cancel()
    worker = nil
    busy = false
    scan = nil
    NotificationCenter.default.post(name: Notification.Name("opsLocalActivityChanged"), object: nil)
    warning = ""
  }

  private func schedule() {
    stop()
    #if !OPS_TEST
      guard let folder, folder.active else { return }
      NotificationCenter.default.addObserver(self, selector: #selector(timeChanged(_:)),
        name: .NSSystemClockDidChange, object: nil)
      NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(timeChanged(_:)),
        name: NSWorkspace.didWakeNotification, object: nil)
      check()
      let wake = Timer(timeInterval: Double(folder.minutes * 60), repeats: true) { [weak self] _ in
        Task { @MainActor in self?.check() }
      }
      wake.tolerance = 5
      RunLoop.main.add(wake, forMode: .common)
      timer = wake
    #endif
  }

  fileprivate func check() {
    guard !busy, let folder, folder.active else { return }
    let ticket = revision
    busy = true
    let task = Task.detached(priority: .utility) { try folder.scan(now: Date()) }
    worker = task
    Task { [weak self] in
      let result = await task.result
      guard let self, self.revision == ticket else { return }
      defer { NotificationCenter.default.post(name: Notification.Name("opsLocalActivityChanged"), object: nil) }
      self.busy = false
      self.worker = nil
      self.scan = nil
      self.expired = false
      defer { self.scheduleExpiry() }
      switch result {
      case .success(let value):
        self.scan = value
        self.warning = ""
      case .failure(WorkflowError.limit):
        self.warning = "Too many files. Keep up to 256 results and 1,024 total entries. No partial counts shown."
      case .failure:
        self.warning = "Folder unavailable or changed. Check access or select the folder again."
      }
    }
  }

  @objc private func terminating(_ notification: Notification) {
    if needsRetry, folder?.active != true { save(folder) }
  }

  fileprivate func save(_ next: WorkflowFolder?) {
    do {
      if let next {
        guard WorkflowFolder.intervals.contains(next.minutes) else { return }
        try JSONEncoder().encode(next).write(to: config, options: .atomic)
      } else if unlink(config.path) != 0 && errno != ENOENT { throw WorkflowError.invalid }
      saveError = ""
      unreadable = false
      needsRetry = false
    } catch {
      if next?.active == true {
        saveError = "Couldn’t save the folder or schedule. Previous settings still apply."
        return
      }
      needsRetry = true
      saveError = "Stopped for this session. Couldn’t update saved settings. Retry before quitting."
    }
    folder = next
    schedule()
  }

  fileprivate func choose() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.allowsMultipleSelection = false
    picker.resolvesAliases = false
    picker.message = "Select a local results folder. This enables automatic checks. No commands run."
    picker.prompt = "Enable checks"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do {
      var next = try WorkflowFolder(url)
      next.minutes = folder?.minutes ?? 5
      save(next)
    } catch {
      saveError = "Choose a dedicated local folder you own. Avoid links and folders writable by others."
    }
  }

  static func show() {
    let model = shared
    if model.panel == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 590),
          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
      window.title = profileName.map { "Workflow results · \($0)" } ?? "Workflow results · Ops Local"
      window.isRestorable = false
      window.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: WorkflowView(model: model))
      host.sizingOptions = []
      window.contentView = host
      window.contentMinSize = NSSize(width: 540, height: 440)
      window.center()
      model.panel = window
    }
    NSApp.activate(ignoringOtherApps: true)
    model.panel?.makeKeyAndOrderFront(nil)
  }
}

private struct WorkflowView: View {
  @ObservedObject var model: WorkflowResults
  @State private var showFormat = false

  private func report(_ scan: WorkflowScan) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      if scan.rejected > 0 {
        Label {
          Text("Unreadable, invalid or duplicate results (\(scan.rejected)). Counts may be incomplete.")
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      }
      if scan.runs.isEmpty {
        Text("No valid results yet. Check the file format below.").foregroundStyle(.secondary)
      } else {
        Text("Latest results").font(.headline)
        ForEach(scan.runs) { job in
          HStack(spacing: 10) {
            let symbol = job.outcome == .failed ? "xmark.circle.fill" :
                         job.outcome == .passed ? "checkmark.circle" : "questionmark.circle"
            let tint: Color = job.outcome == .failed ? .red : job.outcome == .passed ? .primary : .orange
            Label(job.outcome.rawValue.capitalized, systemImage: symbol)
              .foregroundStyle(tint).frame(width: 92, alignment: .leading)
            Text(job.kind.rawValue.capitalized).frame(width: 86, alignment: .leading)
            Text(job.run).lineLimit(1).truncationMode(.middle).help(job.run)
            Spacer()
            Text(job.finished.formatted(date: .abbreviated, time: .shortened))
              .font(.callout).foregroundStyle(.secondary)
          }.accessibilityElement(children: .combine)
          Divider()
        }
      }
    }
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Text("Workflow results").font(.title.bold())
        Text("Read build, test and automation outcomes from one folder while Ops Local runs. No commands run. Results stay in memory. Only the folder and schedule are saved.")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
          Button(model.folder == nil ? "Choose folder…" : "Change folder…") { model.choose() }
          if let folder = model.folder {
            Text(folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
          } else { Text("Checks off").foregroundStyle(.secondary) }
          Spacer()
          if model.folder != nil || !model.saveError.isEmpty {
            Button("Clear") { model.save(nil) }.help("Forget this folder and clear the view. Source files stay intact.")
          }
        }
        if let folder = model.folder {
          HStack {
            Picker("Check every", selection: Binding(get: { folder.minutes }, set: { value in
              var next = folder
              next.minutes = value
              model.save(next)
            })) {
              ForEach(WorkflowFolder.intervals, id: \.self) { Text("\($0) min").tag($0) }
            }.frame(width: 185)
            Spacer()
            Button(folder.active ? "Pause" : "Resume") {
              var next = folder
              next.active.toggle()
              model.save(next)
            }
            Button(model.busy ? "Checking…" : "Check now") { model.check() }
              .disabled(model.busy || !folder.active)
          }
        }
        if model.needsRetry && model.folder?.active != true {
          Button("Retry saving paused settings") { model.save(model.folder) }
        }
        if !model.saveError.isEmpty { Text(model.saveError).foregroundStyle(.orange) }
        if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.orange) }
        Divider()
        DisclosureGroup("Result file format", isExpanded: $showFormat) {
          VStack(alignment: .leading, spacing: 8) {
            Text("Save one UTF-8 object per *.ops-result.json directly in the selected folder. Use exactly these four keys in any order.")
            Text(#"{"run":"ci-42","kind":"build","outcome":"failed","finished_at":1767225600}"#)
              .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            Text("Use a unique run ID of 1–48 ASCII letters, digits, underscores or hyphens. Choose build, test or automation. Outcomes are passed, failed, partial or unknown. Use positive Unix seconds for finished_at.")
            Text("Keep up to 256 files of 2 KB each and 1,024 total entries. Hidden files, symlinks and subfolders are skipped. No logs, extra fields or escapes. Duplicate run IDs count once as unknown.")
          }.fixedSize(horizontal: false, vertical: true).padding(.top, 8)
        }
        Divider()
        if let folder = model.folder, model.warning.isEmpty {
          if !folder.active { Text("Checks paused. Resume to reload results.") }
          else if let snapshot = model.current(at: Date()) {
            VStack(alignment: .leading, spacing: 12) {
              Text("Checked \(snapshot.checked.formatted(date: .abbreviated, time: .shortened)) · Results (\(snapshot.runs.count))")
                .foregroundStyle(.secondary)
              report(snapshot)
            }.frame(maxWidth: .infinity, alignment: .leading)
          } else if model.expired || model.scan != nil {
            Text("Results are out of date. Check again.").foregroundStyle(.orange)
          }
        }
      }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}


#if OPS_TEST
extension WorkflowResults {
  static func test() {
    let fs = FileManager.default
    guard let resolved = realpath(fs.temporaryDirectory.path, nil) else { preconditionFailure("Missing test folder") }
    defer { free(resolved) }
    let profile = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
    let root = profile.appendingPathComponent("jobs")
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    do {
      try fs.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      defer { try? fs.removeItem(at: profile) }
      let model = WorkflowResults(profile: profile)
      precondition(model.folder == nil && model.current(at: now) == nil)
      precondition(model.health(at: now) == "Off")
      try Data("invalid".utf8).write(to: model.config)
      precondition(WorkflowResults(profile: profile).health(at: now).contains("unreadable"))
      var selection = try WorkflowFolder(root)
      model.save(selection)
      precondition(WorkflowResults(profile: profile).folder?.active == true)
      let sample = #"{"run":"ci-42","kind":"build","outcome":"failed","finished_at":1999999999}"#
      let pass = #"{"kind":"test", "run":"ci-43", "finished_at":1999999998, "outcome":"passed"}"#
      let partial = #"{"run":"daily","kind":"automation","outcome":"partial","finished_at":1999999997}"#
      func write(_ name: String, _ content: String) throws {
        try Data(content.utf8).write(to: root.appendingPathComponent(name + ".ops-result.json"))
      }
      let empty = try selection.scan(now: now)
      model.scan = empty
      precondition(model.health(at: now) == "Checked · no results")
      model.warning = "fixture error"
      precondition(model.health(at: now) == "Check failed")
      model.warning = ""
      precondition(empty.summary(from: .distantPast, to: now) == nil)
      try write("one", sample)
      try write("two", pass)
      model.scan = try selection.scan(now: now)
      precondition(model.health(at: now) == "Checked · 2 results")
      try write("three", partial)
      try write(".hidden", sample)
      try fs.createSymbolicLink(at: root.appendingPathComponent("link.ops-result.json"),
          withDestinationURL: root.appendingPathComponent("one.ops-result.json"))
      let valid = try selection.scan(now: now)
      model.scan = valid
      precondition(model.health(at: now).hasPrefix("Partial"))
      let counts = valid.summary(from: .distantPast, to: now)!
      precondition(valid.runs.count == 3 && counts.passed == 1 && counts.failed == 1 && counts.unknown == 1)
      precondition(valid.summary(from: now, to: .distantFuture) == nil)
      precondition(valid.summary(from: now.addingTimeInterval(-2), to: now.addingTimeInterval(-1))?.passed == 1)
      for bad in [sample + " text", sample.replacingOccurrences(of: "failed", with: "success"),
          sample.replacingOccurrences(of: "build", with: "log"), sample.replacingOccurrences(of: "ci-42", with: "../"),
          sample.replacingOccurrences(of: "1999999999", with: "2000000001"),
          sample.replacingOccurrences(of: "1999999999", with: "true"),
          sample.replacingOccurrences(of: "}", with: #","log":"secret"}"#),
          sample.replacingOccurrences(of: "}", with: #","outcome":"passed"}"#)] {
        precondition(WorkflowRun.parse(Data(bad.utf8), now: now) == nil)
      }
      try write("copy", pass)
      try write("corrupt", String(repeating: "x", count: 2049))
      let damaged = try selection.scan(now: now)
      let incomplete = damaged.summary(from: .distantPast, to: now)!
      precondition(incomplete.passed == 0 && incomplete.failed == 1 && incomplete.unknown == 3)
      let dated = damaged.coverage(from: .distantPast, to: now)!
      precondition(dated.unknown == 1 && dated.rejected == 2 && dated.dated == 2)
      let undated = damaged.coverage(from: now, to: .distantFuture)!
      precondition(undated.dated == 0 && undated.rejected == 2)
      precondition(damaged.summary(from: now, to: .distantFuture) == nil)
      model.scan = damaged
      precondition(model.health(at: now).hasPrefix("Partial"))
      precondition(model.health(at: now.addingTimeInterval(300)).hasPrefix("Stale"))
      precondition(model.current(at: now.addingTimeInterval(300)) == nil)
      model.scheduleExpiry()
      precondition(model.expiry?.fireDate == now.addingTimeInterval(300))
      model.expireIfNeeded(at: now.addingTimeInterval(299))
      precondition(model.scan != nil && !model.expired)
      let invalidated = DispatchSemaphore(value: 0)
      let observer = NotificationCenter.default.addObserver(forName: Notification.Name("opsLocalActivityChanged"),
        object: nil, queue: nil) { _ in invalidated.signal() }
      model.expireIfNeeded(at: now.addingTimeInterval(300))
      precondition(model.scan == nil && model.expired && model.expiry == nil)
      NotificationCenter.default.removeObserver(observer)
      precondition(invalidated.wait(timeout: .now()) == .success)
      model.scan = WorkflowScan(runs: valid.runs, rejected: 0, checked: Date().addingTimeInterval(-301))
      model.expired = false
      model.timeChanged(Notification(name: NSWorkspace.didWakeNotification))
      precondition(model.expired && model.scan == nil)
      model.scan = valid
      model.expired = false
      model.scheduleExpiry()
      let pending = model.expiry
      selection.active = false
      model.save(selection)
      precondition(model.scan == nil && WorkflowResults(profile: profile).folder?.active == false)
      precondition(model.health(at: now) == "Paused")
      precondition(pending?.isValid == false && model.expiry == nil && !model.expired)
      // A directory at the settings path forces both write and unlink to
      // fail even in elevated test environments. Restore the old active
      // file before termination to simulate a transient storage failure.
      selection.active = true
      let backup = profile.appendingPathComponent("backup")
      for clear in [false, true] {
        model.save(selection)
        model.scan = valid
        try fs.moveItem(at: model.config, to: backup)
        try fs.createDirectory(at: model.config, withIntermediateDirectories: false)
        var paused = selection
        paused.active = false
        model.save(clear ? nil : paused)
        precondition(model.health(at: now).contains("retry"))
        precondition(model.needsRetry && model.scan == nil && model.folder?.active != true)
        try fs.removeItem(at: model.config)
        try fs.moveItem(at: backup, to: model.config)
        model.terminating(Notification(name: NSApplication.willTerminateNotification))
        let restored = WorkflowResults(profile: profile)
        precondition(!model.needsRetry && restored.saveError.isEmpty)
        precondition(clear ? restored.folder == nil : restored.folder?.active == false)
      }
      precondition(WorkflowResults(profile: profile).folder == nil && fs.fileExists(atPath: root.path))
      for i in 0...256 { try write("excess-\(i)", sample) }
      do { _ = try selection.scan(now: now); preconditionFailure("Unbounded scan") }
      catch WorkflowError.limit {}
      try fs.moveItem(at: root, to: profile.appendingPathComponent("old"))
      try fs.createDirectory(at: root, withIntermediateDirectories: false)
      precondition((try? selection.scan(now: now)) == nil)
      let link = profile.appendingPathComponent("link")
      try fs.createSymbolicLink(at: link, withDestinationURL: root)
      precondition((try? WorkflowFolder(link)) == nil)
      print("Workflow results passed opt-in, schema, incomplete outcomes, limits, expiry, wake, pause, clear and folder identity checks.")
    } catch { preconditionFailure("Workflow fixture failed, \(error)") }
  }
}
#endif

extension WorkflowResults {
  @MainActor static func retryPendingOptOut() -> Bool {
    if shared.needsRetry, shared.folder?.active != true { shared.save(shared.folder) }
    return shared.needsRetry
  }
}
