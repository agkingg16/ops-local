import AppKit
import Darwin
import SwiftUI

// No archive of repository activity. Each request takes a fresh, bounded
// look at local branches and returns counts, never commit contents or IDs.
struct GitActivityCounts: Sendable {
  let repositories: Int
  let unavailable: Int
  let perMinute: [Int: Int]
  var complete: Bool { repositories > 0 && unavailable == 0 }
  var perHour: [Int: Int] {
    var result = [Int: Int]()
    for (minute, count) in perMinute { result[minute / 60, default: 0] += count }
    return result
  }
  var total: Int { perMinute.values.reduce(0, +) }
}

private enum GitFolders {
  static let limit = 8
  static let fileName = "git-projects.json"

  static func load(_ folder: URL) throws -> [String] {
    let file = folder.appendingPathComponent(fileName)
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return [] }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
      info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
      (1...65536).contains(info.st_size),
      let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65536),
      data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
    let paths = try JSONDecoder().decode([String].self, from: data)
    guard paths.count <= limit, Set(paths).count == paths.count,
      paths.allSatisfy({ item in
        item.hasPrefix("/") && item != "/" && item.utf8.count <= 4096
          && !item.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
          && URL(fileURLWithPath: item, isDirectory: true).standardizedFileURL.path == item
      }) else { throw CocoaError(.fileReadCorruptFile) }
    return paths
  }

  static func save(_ paths: [String], in folder: URL) throws {
    let data = try JSONEncoder().encode(paths)
    guard data.count <= 65536, paths.count <= limit else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
  }

  // Resolve aliases at selection time, then reject any subsequently
  // introduced redirect, including a symlinked .git directory.
  static func valid(_ path: String) -> Bool {
    let url = URL(fileURLWithPath: path, isDirectory: true)
    guard path != "/", path.hasPrefix("/"), path.utf8.count <= 4096,
      !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      url.resolvingSymlinksInPath().path == path,
      (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    else { return false }
    // Do not follow gitfiles into a different folder, submodules, object
    // alternates or shallow histories that could give misleading totals.
    for part in [".git", ".git/objects", ".git/refs", ".git/refs/heads"] {
      var info = stat()
      guard lstat(path + "/" + part, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return false }
    }
    for part in ["HEAD", "config"] {
      var info = stat()
      guard lstat(path + "/.git/" + part, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return false }
    }
    for part in ["commondir", "shallow", "objects/info/alternates", "info/grafts"] {
      var info = stat()
      guard lstat(path + "/.git/" + part, &info) != 0 && errno == ENOENT else { return false }
    }
    return true
  }
}

// Every entry point uses the same gate for this running profile. Revoke
// before touching disk so a failed Forget cannot leave an old selection
// readable by Home, Timeline, or an automatic report.
final class GitReadGate: @unchecked Sendable {
  static let shared = GitReadGate()
  private let lock = NSLock()
  private var generation = 0
  private var paused = false

  struct Permit: Sendable {
    fileprivate let gate: GitReadGate
    fileprivate let generation: Int
    private var valid: Bool { !gate.paused && gate.generation == generation && !Task.isCancelled }
    var active: Bool { gate.lock.withLock { valid } }

    func launch(_ action: () throws -> Void) throws {
      try gate.lock.withLock {
        guard valid else { throw CancellationError() }
        try action()
      }
    }
  }

  func permit() -> Permit { lock.withLock { Permit(gate: self, generation: generation) } }
  func pause() { lock.withLock { generation &+= 1; paused = true } }
  func resume() { lock.withLock { generation &+= 1; paused = false } }
}

// Invoke only Apple Git directly. Avoid the developer-tools install prompt,
// pager, credential helpers, hooks, remote transports and lazy object fetches.
private enum GitReader {
  static let maximum = 50_000
  static var tool: String? {
    for path in ["/Library/Developer/CommandLineTools/usr/bin/git",
                 "/Applications/Xcode.app/Contents/Developer/usr/bin/git"] {
      var info = stat()
      if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
         info.st_uid == 0, info.st_mode & 0o022 == 0, access(path, X_OK) == 0 { return path }
    }
    return nil
  }

  static func run(_ executable: String, _ args: [String], deadline: ContinuousClock.Instant, permit: GitReadGate.Permit) -> Data? {
    guard ContinuousClock.now < deadline else { return nil }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = args
    task.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
    task.environment = [
      "PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": "/var/empty",
      "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "",
      "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0",
      "GIT_EXEC_PATH": "/var/empty"
    ]
    task.standardInput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    let output = Pipe()
    task.standardOutput = output
    let fd = output.fileHandleForReading.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
    do { try permit.launch { try task.run() } } catch { return nil }
    defer {
      if task.isRunning { task.terminate() }
    }
    var data = Data(), chunk = [UInt8](repeating: 0, count: 16384)
    while ContinuousClock.now < deadline && permit.active {
      let n = Darwin.read(fd, &chunk, chunk.count)
      if n > 0 {
        guard n <= 1_048_576 - data.count else { return nil }
        data.append(contentsOf: chunk.prefix(n))
      } else if n == 0 {
        if !task.isRunning {
          return task.terminationReason == .exit && task.terminationStatus == 0 ? data : nil
        }
        usleep(15_000)
      } else if errno == EAGAIN || errno == EINTR || errno == EWOULDBLOCK {
        usleep(15_000)
      } else { return nil }
    }
    return nil
  }

  static func parse(_ data: Data, start: Int, end: Int) -> [Int: Int]? {
    if data.isEmpty { return [:] }
    guard data.last == 10, data.first != 10 else { return nil }
    var result = [Int: Int]()
    let lines = data.dropLast().split(separator: 10, maxSplits: maximum, omittingEmptySubsequences: false)
    guard lines.count <= maximum else { return nil }
    for line in lines {
      guard !line.isEmpty, line.count <= 12, line.allSatisfy({ (48...57).contains($0) }),
        let stamp = Int(String(decoding: line, as: UTF8.self)) else { return nil }
      if stamp >= start && stamp < end { result[stamp / 60, default: 0] += 1 }
    }
    return result
  }

  static func read(_ path: String, start: Int, end: Int, deadline: ContinuousClock.Instant,
                   permit: GitReadGate.Permit) -> [Int: Int]? {
    guard permit.active, let tool, GitFolders.valid(path), ContinuousClock.now < deadline else { return nil }
    let args = ["--no-pager", "--no-optional-locks", "--no-replace-objects", "--git-dir=" + path + "/.git",
                "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false",
                "-c", "log.showSignature=false", "-c", "gc.auto=0", "-c", "protocol.allow=never",
                "-c", "credential.helper=", "-c", "core.askPass=/usr/bin/false",
                "log", "--no-ext-diff", "--no-textconv", "--branches", "--no-notes", "--no-patch", "--no-show-signature", "--no-decorate",
                "--no-color", "--format=%ct", "--max-count=\(maximum + 1)", "--since-as-filter=@\(start)", "--until=@\(end - 1)", "--"]
    guard let data = run(tool, args, deadline: deadline, permit: permit), permit.active, ContinuousClock.now < deadline else { return nil }
    return parse(data, start: start, end: end)
  }
}

private struct GitSummary: Sendable {
  var entries = [String: [Int: Int]]()
  var paths = [String]()
  var invalid = false

  var counts: GitActivityCounts {
    var data = [Int: Int]()
    for bucket in entries.values {
      for (minute, count) in bucket { data[minute, default: 0] += count }
    }
    return GitActivityCounts(repositories: paths.count,
      unavailable: invalid ? max(1, paths.count) : paths.count - entries.count, perMinute: data)
  }
}

private actor GitScan {
  static let shared = GitScan()
  func scan(_ folder: URL, from: Date, to: Date, permit: GitReadGate.Permit) -> GitSummary {
    guard permit.active, from.timeIntervalSince1970 >= 0, to.timeIntervalSince1970 <= 253402300799,
      from < to, to.timeIntervalSince(from) <= 32 * 86400,
      let paths = try? GitFolders.load(folder) else { return GitSummary(invalid: true) }
    let start = Int(ceil(from.timeIntervalSince1970)), end = Int(ceil(to.timeIntervalSince1970))
    var summary = GitSummary(paths: paths)
    let limit = ContinuousClock.now + .seconds(12)
    for path in paths {
      guard permit.active, ContinuousClock.now < limit,
        (try? GitFolders.load(folder)) == paths else { break }
      let deadline = min(limit, ContinuousClock.now + .seconds(4))
      if let counts = GitReader.read(path, start: start, end: end, deadline: deadline, permit: permit) {
        summary.entries[path] = counts
      }
    }
    // Never return an in-flight read after a user forgets a repository.
    guard permit.active, (try? GitFolders.load(folder)) == paths else { return GitSummary(invalid: true) }
    return summary
  }
}

@MainActor private final class GitSelection: ObservableObject {
  @Published var summary = GitSummary()
  @Published var busy = false
  @Published var issue: String?
  @Published var end = Date()
  private var reader: Task<Void, Never>?
  private var generation = 0

  private let folder: URL
  private let gate: GitReadGate
  private enum Removal { case all, one(String) }
  @Published private var pending: Removal?
  var needsRetry: Bool { pending != nil }

  init(folder: URL = liveState, gate: GitReadGate = .shared) {
    self.folder = folder
    self.gate = gate
  }

  func refresh() {
    guard !needsRetry else { return }
    generation += 1
    let token = generation
    reader?.cancel()
    issue = nil
    busy = true
    // Align the seven rolling 24-hour intervals to complete minutes.
    let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
    end = now
    summary = GitSummary(paths: (try? GitFolders.load(folder)) ?? [])
    let permit = gate.permit()
    reader = Task {
      let response = await GitScan.shared.scan(folder, from: now.addingTimeInterval(-7 * 86400), to: now, permit: permit)
      guard generation == token else { return }
      summary = response
      busy = false
      if response.invalid { issue = "Couldn’t read git-projects.json. No settings were replaced." }
      else if response.counts.unavailable > 0 {
        issue = "Some repositories couldn’t be read. Check folder access, local Git tools and history size."
      }
    }
  }

  func choose() {
    guard !needsRetry else { return }
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.resolvesAliases = false
    picker.allowsMultipleSelection = false
    picker.prompt = "Add repository"
    picker.message = "Choose a local Git repository root you trust. Only commit times are counted."
    guard picker.runModal() == .OK, let url = picker.url else { return }
    let path = url.resolvingSymlinksInPath().path
    guard GitFolders.valid(path) else {
      issue = "Choose an owned, non-shallow repository root with a local .git directory. Linked worktrees aren’t supported."
      return
    }
    guard let paths = try? GitFolders.load(folder) else { issue = "Saved list unavailable."; return }
    // A case-insensitive volume may resolve two spellings to the same directory.
    var candidate = stat()
    guard lstat(path, &candidate) == 0 else { issue = "The chosen folder is unavailable."; return }
    guard !paths.contains(where: { existing in
      var item = stat()
      return existing == path || (lstat(existing, &item) == 0
        && item.st_dev == candidate.st_dev && item.st_ino == candidate.st_ino)
    }) else { issue = "That folder is already selected."; return }
    do {
      try GitFolders.save(paths + [path], in: folder)
      gate.resume() // Invalidate scans of the previous selection on addition too.
      changed()
    } catch { issue = "Couldn’t save the repository list. Your previous choices are unchanged." }
  }

  private func changed() {
    NotificationCenter.default.post(name: Notification.Name("opsLocalGitSelectionChanged"), object: nil)
    refresh()
  }

  func reset() { revoke(.all) }

  func forget(_ path: String) {
    guard !needsRetry else { return }
    revoke(.one(path))
  }

  private func revoke(_ removal: Removal) {
    gate.pause()
    generation += 1
    reader?.cancel()
    reader = nil
    busy = false
    summary = GitSummary(invalid: true)
    pending = removal
    retryStop()
  }

  func retryStop() {
    guard let pending else { return }
    do {
      // Re-read before retrying so we never restore a stale selection.
      let next: [String]
      switch pending {
      case .all: next = []
      case .one(let path): next = try GitFolders.load(folder).filter { $0 != path }
      }
      try GitFolders.save(next, in: folder)
      self.pending = nil
      gate.resume()
    } catch {
      issue = "All Git reads are paused for this session. Couldn’t save the removal. Retry before quitting or the previous selection may resume."
    }
    changed()
  }
}

private struct GitPanel: View {
  @ObservedObject var model: GitSelection
  @State private var confirmReset = false

  private var counts: GitActivityCounts { model.summary.counts }

  private var bars: [Int] {
    let end = Int(model.end.timeIntervalSince1970 / 60)
    var values = [Int](repeating: 0, count: 7)
    for (minute, n) in counts.perMinute {
      let index = 6 - (end - 1 - minute) / 1440
      if values.indices.contains(index) { values[index] += n }
    }
    return values
  }

  private var chart: some View {
    let values = bars
    let largest = max(1, values.max() ?? 1)
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(counts.total == 1 ? "1 commit" : "\(counts.total) commits").font(.title2.bold())
        Spacer()
        Text("7 days ending \(model.end.formatted(date: .abbreviated, time: .shortened))")
          .font(.callout).foregroundStyle(.secondary)
      }
      HStack(alignment: .bottom, spacing: 10) {
        ForEach(0..<7, id: \.self) { i in
          let finish = model.end.addingTimeInterval(Double(i - 6) * 86400)
          let label = finish.formatted(.dateTime.month(.abbreviated).day())
          let help = "24 hours ending " + finish.formatted(date: .abbreviated, time: .shortened)
          VStack(spacing: 5) {
            Text("\(values[i])").monospacedDigit()
            RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(values[i] == 0 ? 0.15 : 0.8))
              .frame(height: max(2, 65 * CGFloat(values[i]) / CGFloat(largest)))
            Text(label).font(.caption)
          }.frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help + ", \(values[i]) commits")
            .help(help)
        }
      }
    }.padding(15).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
  }

  private func repository(_ path: String) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: URL(fileURLWithPath: path).lastPathComponent).font(.headline).lineLimit(1)
        Text(verbatim: (path as NSString).abbreviatingWithTildeInPath)
          .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }.privacySensitive()
      Spacer()
      if !model.busy {
        if let data = model.summary.entries[path] {
          Text("\(data.values.reduce(0, +)) commits").monospacedDigit()
        } else { Text("Unavailable").foregroundStyle(.orange) }
      }
      Button("Forget") { model.forget(path) }.help("Stop reading this folder. Its files stay untouched.")
    }.padding(.vertical, 5)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Git activity").font(.largeTitle.bold())
        Spacer()
        if model.busy { ProgressView().controlSize(.small) }
        Button("Refresh") { model.refresh() }.disabled(model.busy || model.needsRetry)
        Button("Add repository…") { model.choose() }.buttonStyle(.borderedProminent)
          .disabled(model.summary.invalid || counts.repositories >= GitFolders.limit || model.busy)
      }
      Text("Local branches through the last full minute. Includes other contributors and merges. Each checkout counts separately.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let issue = model.issue {
        Text(issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if model.needsRetry {
        Button("Retry saving removal") { model.retryStop() }
      }
      if model.summary.invalid {
        Button("Reset saved selection…") { confirmReset = true }
          .alert("Forget saved repository paths?", isPresented: $confirmReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset selection", role: .destructive) { model.reset() }
          } message: { Text("Only the saved selection for this profile will be replaced. Repository files are unaffected.") }
      }
      if counts.complete && !model.busy { chart }
      if model.summary.paths.isEmpty && !model.summary.invalid && !model.busy {
        Label("No repositories selected", systemImage: "folder.badge.plus").font(.headline)
        Text("Add up to eight trusted local folders. Install Apple’s command line tools or Xcode to read Git activity.")
          .fixedSize(horizontal: false, vertical: true)
      }
      ScrollView {
        VStack(spacing: 4) {
          ForEach(model.summary.paths, id: \.self) { path in
            repository(path)
            Divider()
          }
        }
      }
      Text("Only folder paths are saved here. Timeline and reports can use Git counts. Reports may retain totals. No fetch or push. Forget leaves the folder untouched.")
        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
    }.padding(20)
  }
}

enum GitActivity {
  nonisolated static func counts(from: Date, to: Date, permit: GitReadGate.Permit = GitReadGate.shared.permit()) async -> GitActivityCounts {
    await GitScan.shared.scan(liveState, from: from, to: to, permit: permit).counts
  }

  @MainActor private static var panel: NSWindow?
  @MainActor private static let selection = GitSelection()

  @MainActor static func show() {
    if panel == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 560),
        styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
      window.title = profileName.map { "Git activity · \($0)" } ?? "Git activity · Ops Local"
      window.isRestorable = false
      window.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: GitPanel(model: selection))
      host.sizingOptions = []
      window.contentView = host
      window.contentMinSize = NSSize(width: 535, height: 500)
      window.setContentSize(NSSize(width: 600, height: 560))
      window.center()
      panel = window
    }
    selection.refresh()
    NSApp.activate(ignoringOtherApps: true)
    panel?.makeKeyAndOrderFront(nil)
  }

  #if OPS_TEST
  @MainActor static func test() {
    let records = GitReader.parse(Data("59\n60\n61\n120\n180\n".utf8), start: 60, end: 180)
    precondition(records == [1: 2, 2: 1])
    for invalid in ["bad\n", "120", "\n", "1\n\n2\n", "0 1\n", "-1\n", String(repeating: "1\n", count: 50001)] {
      precondition(GitReader.parse(Data(invalid.utf8), start: 0, end: 5) == nil)
    }
    precondition(GitReader.parse(Data(), start: 0, end: 5)?.isEmpty == true)
    let counts = GitActivityCounts(repositories: 2, unavailable: 0, perMinute: [59: 1, 60: 2, 61: 3])
    precondition(counts.perHour == [0: 1, 1: 5] && counts.total == 6 && counts.complete)
    precondition(!GitSummary(paths: ["unavailable"]).counts.complete && !GitSummary().counts.complete)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let selected = root.resolvingSymlinksInPath().path
      try GitFolders.save([selected], in: root)
      let restored = try GitFolders.load(root)
      precondition(restored == [selected])
      try GitFolders.save([], in: root)
      let empty = try GitFolders.load(root)
      precondition(empty.isEmpty)
      let file = root.appendingPathComponent(GitFolders.fileName)
      try Data("bad".utf8).write(to: file)
      precondition((try? GitFolders.load(root)) == nil)
      precondition(!GitFolders.valid(selected))
      let repo = root.appendingPathComponent("fixture", isDirectory: true)
      let dotGit = repo.appendingPathComponent(".git", isDirectory: true)
      for dir in ["objects", "refs/heads"] {
        try FileManager.default.createDirectory(at: dotGit.appendingPathComponent(dir), withIntermediateDirectories: true)
      }
      for name in ["HEAD", "config"] { try Data().write(to: dotGit.appendingPathComponent(name)) }
      precondition(GitFolders.valid(repo.resolvingSymlinksInPath().path))
      try Data().write(to: dotGit.appendingPathComponent("shallow"))
      precondition(!GitFolders.valid(repo.resolvingSymlinksInPath().path))
      let gate = GitReadGate()
      let model = GitSelection(folder: root, gate: gate)
      let fs = FileManager.default
      let saved = root.appendingPathComponent("saved")
      for reset in [false, true] {
        try GitFolders.save([selected, selected + "/other"], in: root)
        let original = gate.permit()
        model.refresh()
        precondition(model.busy && original.active)
        try fs.moveItem(at: file, to: saved)
        try fs.createDirectory(at: file, withIntermediateDirectories: false)
        if reset { model.reset() } else { model.forget(selected) }
        precondition(!original.active && !model.busy && model.needsRetry && model.summary.invalid)
        let during = gate.permit()
        try fs.removeItem(at: file)
        try fs.moveItem(at: saved, to: file)
        model.refresh()
        precondition(!model.busy && !during.active && !gate.permit().active)
        do {
          try during.launch { preconditionFailure("Launched after opt-out") }
          preconditionFailure("Missing cancellation")
        } catch is CancellationError {}
        model.retryStop()
        let remaining = try GitFolders.load(root)
        precondition(remaining == (reset ? [] : [selected + "/other"]))
        precondition(!model.needsRetry && gate.permit().active && !original.active && !during.active)
      }
      model.summary = GitSummary(entries: [selected: [1: 2]], paths: [selected])
      let host = NSHostingView(rootView: GitPanel(model: model))
      host.sizingOptions = []
      host.frame = NSRect(x: 0, y: 0, width: 535, height: 500)
      host.layoutSubtreeIfNeeded()
    } catch { fatalError("Git preferences fixture failed") }
    print("Git activity passed local selection, invalid input, limits, time buckets and missing data checks.")
  }
  #endif
}
