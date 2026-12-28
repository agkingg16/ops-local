import AppKit
import CryptoKit
import Darwin
import SwiftUI

// A rebuildable, in-memory index. Only selected folders, collection settings and
// manual rates are saved. No local chats, raw IDs or source filenames are stored.
struct UsageMetadataSummary: Sendable {
  let provider: String
  var events = 0
  var sessions = 0
  var unknownModels = 0
  var unknownProjects = 0
  var tokens: Int64 = 0
  var incomplete = 0
  var partial = false
  var updated: Date?
  var priced = 0
  var estimate: Double?
}

private enum TranscriptTool: String, CaseIterable, Codable, Identifiable, Sendable {
  case claude = "Claude Code", codex = "Codex"
  var id: String { rawValue }
  var hint: String { self == .claude ? "~/.claude/projects" : "~/.codex/sessions" }
  func recognizes(_ name: String) -> Bool {
    guard name.hasSuffix(".jsonl") else { return false }
    let stem = String(name.dropLast(6))
    switch self {
    case .claude:
      return UUID(uuidString: stem) != nil || (stem.hasPrefix("agent-") && stem.dropFirst(6).allSatisfy(\.isHexDigit) && stem.count > 6)
    case .codex:
      return stem.hasPrefix("rollout-") && UUID(uuidString: String(stem.suffix(36))) != nil
    }
  }
}

private struct ManualRate: Codable, Equatable, Sendable {
  let input, output: Double
  var valid: Bool { (0...1_000_000).contains(input) && (0...1_000_000).contains(output) }
}

private struct TranscriptSettings: Codable, Sendable {
  var path: String?
  var enabled = false
  var minutes = 15
  var rates: [String: ManualRate] = [:]
  var valid: Bool {
    [5, 15, 60].contains(minutes) && (!enabled || path != nil) &&
    (path.map { $0.hasPrefix("/") && $0 != "/" && $0.utf8.count <= 4096 && !$0.utf8.contains(0) } ?? true) &&
    rates.count <= 128 && rates.allSatisfy { label($0.key, model: true) == $0.key && $0.value.valid }
  }
}

private let secretPrefix = try! NSRegularExpression(
  pattern: #"(?i)(sk-|gh[pours]_|github_pat_|glpat-|xox[bpars]-|AIza|AKIA|ASIA|eyJ|[0-9a-f]{32})"#)

private func label(_ raw: String?, model: Bool = false) -> String? {
  guard let raw, (1...100).contains(raw.utf8.count), raw != ".", raw != "..",
        raw.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
          || (97...122).contains($0) || "-_.:".utf8.contains($0) || (!model && $0 == 32) }),
        secretPrefix.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) == nil
  else { return nil }
  return raw
}

private func workspace(_ raw: String?) -> String? {
  guard let raw, raw.hasPrefix("/"), raw != "/", raw.utf8.count <= 4096,
        raw != FileManager.default.homeDirectoryForCurrentUser.path else { return nil }
  return label(String(raw.split(separator: "/").last ?? ""))
}

private struct UsagePair: Equatable, Sendable {
  let input, output: Int64
  init?(_ input: Int64?, _ output: Int64?) {
    guard let input, let output, (0...1_000_000_000).contains(input),
          (0...1_000_000_000).contains(output) else { return nil }
    self.input = input
    self.output = output
  }
}

private struct MetadataEvent: Equatable, Sendable {
  let at: Date
  let model, project: String?
  let session: MetadataID?
  let pair: UsagePair?
}

// The decoder only requests fields explicitly declared here. In particular,
// never inspect a content block, prompt, reasoning, credentials or tool output.
private struct TranscriptLine: Decodable {
  let type: String
  let timestamp, cwd: String?
  let session: String?
  let message: Message?
  let payload: Payload?
  enum CodingKeys: String, CodingKey { case type, timestamp, cwd, message, payload, sessionId, session_id }
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    type = try fields.decode(String.self, forKey: .type)
    timestamp = try? fields.decode(String.self, forKey: .timestamp)
    cwd = type == "assistant" ? try? fields.decode(String.self, forKey: .cwd) : nil
    session = type == "assistant" ? ((try? fields.decode(String.self, forKey: .sessionId))
      ?? (try? fields.decode(String.self, forKey: .session_id))) : nil
    message = type == "assistant" ? try fields.decodeIfPresent(Message.self, forKey: .message) : nil
    switch type {
    case "session_meta", "turn_context", "event_msg":
      payload = try fields.decodeIfPresent(Payload.self, forKey: .payload)
    default: payload = nil
    }
  }
  struct Message: Decodable {
    let id, model: String?
    let usage: Counts?
  }
  struct Payload: Decodable {
    let type, session_id, id, cwd, model: String?
    let info: Info?
    struct Info: Decodable {
      let total_token_usage, last_token_usage: Counts?
    }
  }
  struct Counts: Decodable {
    let input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens, total_tokens: Int64?
    var claude: UsagePair? {
      guard let input = input_tokens, (0...1_000_000_000).contains(input) else { return nil }
      let cache = [cache_read_input_tokens, cache_creation_input_tokens].compactMap { $0 }
      guard cache.allSatisfy({ (0...1_000_000_000).contains($0) }) else { return nil }
      return UsagePair(input + cache.reduce(0, +), output_tokens)
    }
    var codex: UsagePair? {
      guard let pair = UsagePair(input_tokens, output_tokens),
            total_tokens == pair.input + pair.output else { return nil }
      return pair
    }
  }
}

private typealias MetadataID = SHA256.Digest
private struct FileUsage: Sendable {
  var events: [MetadataID: MetadataEvent] = [:]
  var malformed = 0
  var uncertain = 0
}

private struct TranscriptParser {
  let source: TranscriptTool
  let now: Date
  let decoder = JSONDecoder()
  let simple = ISO8601DateFormatter()
  let precise: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  var file = FileUsage()
  private var session: String?
  private var cwd: String?
  private var model: String?
  private var prior: Int64?
  init(_ tool: TranscriptTool, now: Date) { source = tool; self.now = now }

  mutating func broken() {
    file.malformed += 1
    model = nil
    cwd = nil
    prior = nil
  }

  mutating func add(_ bytes: Data) {
    if bytes.isEmpty { return }
    guard let line = try? decoder.decode(TranscriptLine.self, from: bytes) else { broken(); return }
    let key: String
    let eventModel, project: String?
    let counts: UsagePair?
    var checkpoint: Int64?
    switch source {
    case .claude:
      guard line.type == "assistant", line.message?.model != "<synthetic>" else { return }
      guard let message = line.message, let id = message.id, !id.isEmpty, id.utf8.count <= 256 else {
        file.malformed += 1; return
      }
      key = id
      session = label(line.session)
      eventModel = label(message.model, model: true)
      project = workspace(line.cwd)
      counts = message.usage?.claude
    case .codex:
      guard let p = line.payload else {
        if line.type == "session_meta" { session = nil; broken() }
        else if line.type == "turn_context" { broken() }
        return
      }
      if line.type == "session_meta" {
        session = label(p.session_id ?? p.id)
        cwd = workspace(p.cwd)
        model = nil
        prior = nil
        return
      }
      if line.type == "turn_context" {
        model = label(p.model, model: true)
        if p.cwd != nil { cwd = workspace(p.cwd) }
        return
      }
      guard line.type == "event_msg", p.type == "token_count", let info = p.info else { return }
      guard let session, let total = info.total_token_usage?.total_tokens, total > 0 else {
        file.malformed += 1; return
      }
      // Do not let a future or corrupt line suppress a later valid checkpoint.
      checkpoint = total
      key = "\(session):\(total)"
      eventModel = model
      project = cwd
      // Cumulative snapshots may include inherited context. Count only the
      // latest explicit response, never the running total or its carried seed.
      let last = info.last_token_usage
      let valid = last?.codex
      if let previous = prior, previous != total,
         let n = last?.total_tokens, total - previous != n {
        file.uncertain += 1
      }
      counts = (last?.total_tokens ?? Int64.max) <= total ? valid : nil
    }
    guard let raw = line.timestamp, (20...64).contains(raw.utf8.count),
          raw.hasSuffix("Z") || raw.suffix(6).first == "+" || raw.suffix(6).first == "-",
          let at = precise.date(from: raw) ?? simple.date(from: raw),
          at <= now else { file.malformed += 1; return }
    if let checkpoint { prior = checkpoint }
    guard now.timeIntervalSince(at) <= 30 * 86400 else { return }
    let id = SHA256.hash(data: Data(key.utf8))
    let sid = session.map { SHA256.hash(data: Data($0.utf8)) }
    let event = MetadataEvent(at: at, model: eventModel, project: project, session: sid, pair: counts)
    if let old = file.events[id] {
      if old.pair == nil && counts != nil { file.events[id] = event }
      else if old.pair != counts && counts != nil { file.uncertain += 1 }
    } else { file.events[id] = event }
  }
}


private struct SourceStamp: Hashable, Sendable {
  let device: dev_t
  let inode: ino_t
  let size, seconds, ns, changed, changedNS: Int64
  init(_ s: stat) {
    device = s.st_dev
    inode = s.st_ino
    size = s.st_size
    seconds = Int64(s.st_mtimespec.tv_sec)
    ns = Int64(s.st_mtimespec.tv_nsec)
    changed = Int64(s.st_ctimespec.tv_sec)
    changedNS = Int64(s.st_ctimespec.tv_nsec)
  }
}

private struct MetadataResult: Sendable {
  var files = 0
  var skipped = 0
  var malformed = 0
  var duplicates = 0
  var conflicts = 0
  var events: [MetadataID: MetadataEvent] = [:]
  var updated: Date?
  var partial: Bool { files == 0 || events.isEmpty || skipped > 0 || malformed > 0 || conflicts > 0 }

  mutating func merge(_ file: FileUsage) {
    files += 1
    malformed += file.malformed
    conflicts += file.uncertain
    for (key, event) in file.events {
      if let prior = events[key] {
        duplicates += 1
        if prior.pair == nil, event.pair != nil { events[key] = event }
        else if prior.pair != event.pair, event.pair != nil { conflicts += 1 }
      } else { events[key] = event }
    }
  }
}

private actor TranscriptEngine {
  private var cache: [SourceStamp: FileUsage] = [:]
  private var root: String?
  private let tool: TranscriptTool
  init(_ tool: TranscriptTool) { self.tool = tool }
  func forget() { cache = [:]; root = nil }

  static func valid(_ folder: URL) -> Bool {
    let path = folder.path
    var s = stat()
    guard folder.isFileURL, path.hasPrefix("/"), path != "/", path.utf8.count <= 4096,
      path != FileManager.default.homeDirectoryForCurrentUser.path,
      folder.resolvingSymlinksInPath().path == path,
      lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid(),
      s.st_mode & 0o022 == 0, s.st_flags & UInt32(SF_DATALESS) == 0,
      (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    else { return false }
    return true
  }

  private func read(_ path: String, stamp: SourceStamp, now: Date,
                    deadline: ContinuousClock.Instant, limit: Int) -> FileUsage? {
    guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var s = stat()
    guard fstat(fd, &s) == 0, SourceStamp(s) == stamp, s.st_uid == geteuid(), s.st_mode & 0o022 == 0,
      s.st_nlink == 1, s.st_mode & S_IFMT == S_IFREG, s.st_flags & UInt32(SF_DATALESS) == 0
    else { return nil }

    var parser = TranscriptParser(tool, now: now)
    var buffer = [UInt8](repeating: 0, count: 65536)
    var line = Data()
    var oversize = false
    var remaining = Int(stamp.size)
    while remaining > 0 {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
      let n = Darwin.read(fd, &buffer, min(buffer.count, remaining))
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { return nil }
      remaining -= n
      var start = 0
      while start < n {
        let end = buffer[start..<n].firstIndex(of: 10) ?? n
        if !oversize {
          if line.count + end - start > 2 * 1024 * 1024 {
            line.removeAll()
            oversize = true
            parser.broken()
          } else { line.append(contentsOf: buffer[start..<end]) }
        }
        if end < n {
          if !oversize { parser.add(line) }
          line.removeAll(keepingCapacity: true)
          oversize = false
          if parser.file.events.count > limit || Task.isCancelled || ContinuousClock.now >= deadline { return nil }
        }
        start = end + 1
      }
    }
    // A trailing line may still be in the process of being written.
    if !line.isEmpty { parser.broken() }
    guard fstat(fd, &s) == 0, SourceStamp(s) == stamp else { return nil }
    return parser.file
  }

  func scan(folder: URL, now: Date = Date()) -> MetadataResult {
    guard !Task.isCancelled else { forget(); return MetadataResult(skipped: 1) }
    let deadline = ContinuousClock.now + .seconds(10)
    var result = MetadataResult()
    if root != folder.path { forget(); root = folder.path }
    let fs = FileManager.default
    guard Self.valid(folder) else { forget(); result.skipped = 1; return result }
    var hadErrors = false
    guard let items = fs.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in hadErrors = true; return !Task.isCancelled && ContinuousClock.now < deadline }) else {
      forget(); result.skipped = 1; return result
    }
    var candidates: [(URL, SourceStamp)] = []
    var count = 0
    for case let url as URL in items {
      count += 1
      if count > 24_000 || Task.isCancelled || ContinuousClock.now >= deadline {
        result.skipped += 1; break
      }
      if items.level > 9 { items.skipDescendants(); result.skipped += 1; continue }
      var s = stat()
      if lstat(url.path, &s) != 0 || s.st_mode & S_IFMT == S_IFLNK || s.st_flags & UInt32(SF_DATALESS) != 0 {
        items.skipDescendants()
        result.skipped += 1
        continue
      }
      if s.st_mode & S_IFMT == S_IFDIR {
        if s.st_uid != geteuid() || s.st_mode & 0o022 != 0 || (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) != true {
          items.skipDescendants(); result.skipped += 1
        }
        continue
      }
      guard tool.recognizes(url.lastPathComponent) else { continue }
      guard s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(), s.st_mode & 0o022 == 0, s.st_nlink == 1, s.st_size > 0
      else { result.skipped += 1; continue }
      let stamp = SourceStamp(s)
      if Double(stamp.seconds) + 1 >= now.timeIntervalSince1970 - 30 * 86400 {
        candidates.append((url, stamp))
      }
    }
    if hadErrors { result.skipped += 1 }
    candidates.sort { $0.1.seconds == $1.1.seconds ? $0.0.path < $1.0.path : $0.1.seconds > $1.1.seconds }
    result.skipped += max(0, candidates.count - 4096)
    var fresh: [SourceStamp: FileUsage] = [:]
    var bytes: Int64 = 128 * 1024 * 1024
    var slots = 100_000
    for (url, stamp) in candidates.prefix(4096) {
      if Task.isCancelled { forget(); return MetadataResult(skipped: 1) }
      guard ContinuousClock.now < deadline else { result.skipped += 1; break }
      if let old = cache[stamp], old.events.count <= slots,
         old.malformed == 0, old.events.values.allSatisfy({
           (0...2_592_000).contains(now.timeIntervalSince($0.at))
         }) {
        fresh[stamp] = old
        slots -= old.events.count
        result.merge(old)
      } else if bytes >= stamp.size, slots > 0, ContinuousClock.now < deadline {
        bytes -= stamp.size
        guard let file = read(url.path, stamp: stamp, now: now, deadline: deadline, limit: slots) else {
          result.skipped += 1
          continue
        }
        fresh[stamp] = file
        slots -= file.events.count
        result.merge(file)
      } else { result.skipped += 1 }
    }
    cache = fresh
    if result.files > 0 { result.updated = now }
    return result
  }
}


private struct UsageAggregate: Identifiable {
  let id: String
  var events = 0, incomplete = 0, priced = 0
  var input: Int64 = 0, output: Int64 = 0
  var estimate = 0.0
  mutating func add(_ event: MetadataEvent, rates: [String: ManualRate]) {
    events += 1
    guard let counts = event.pair else { incomplete += 1; return }
    input += counts.input
    output += counts.output
    if let key = event.model, let rate = rates[key], rate.valid {
      priced += 1
      estimate += (Double(counts.input) * rate.input + Double(counts.output) * rate.output) / 1_000_000
    }
  }
}

private struct SessionTotals {
  var all = UsageAggregate(id: "All")
  var sessions = Set<MetadataID>()
  var unknownModels = 0, unknownProjects = 0
  var byModel = [String:UsageAggregate]()
  var byProject = [String:UsageAggregate]()
  init(_ result: MetadataResult, rates: [String: ManualRate], hours: Int, now: Date = Date()) {
    self.init(result, rates: rates, from: now.addingTimeInterval(-Double(hours) * 3600),
      to: Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate.nextUp))
  }
  init(_ result: MetadataResult, rates: [String: ManualRate], from start: Date, to end: Date,
       groupLabels: Bool = true) {
    for event in result.events.values where event.at >= start && event.at < end {
      all.add(event, rates: rates)
      if let session = event.session { sessions.insert(session) }
      if event.model == nil { unknownModels += 1 }
      if event.project == nil { unknownProjects += 1 }
      guard groupLabels else { continue }
      let model = event.model ?? "Unknown model", project = event.project ?? "Unknown project"
      byModel[model, default: UsageAggregate(id: model)].add(event, rates: rates)
      byProject[project, default: UsageAggregate(id: project)].add(event, rates: rates)
    }
  }
}

@MainActor private final class SessionSource: ObservableObject {
  let tool: TranscriptTool
  private let file: URL
  private let engine: TranscriptEngine
  @Published private(set) var settings = TranscriptSettings()
  @Published private(set) var busy = false
  @Published private(set) var result = MetadataResult()
  @Published private(set) var warning = ""
  private var task: Task<Void,Never>?
  private var generation = 0
  private var lastAttempt: Date?
  private var timer: Timer?

  init(_ source: TranscriptTool, profile: URL) {
    tool = source
    engine = TranscriptEngine(source)
    file = profile.appendingPathComponent(source == .claude ? "usage-claude.json" : "usage-codex.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    guard fd >= 0 else { warning = "Couldn’t read source settings. Choose the folder again."; return }
    defer { close(fd) }
    var s = stat()
    guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
      s.st_mode & S_IFMT == S_IFREG, s.st_mode & 0o077 == 0, (1...65536).contains(s.st_size),
      let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65536),
      bytes.count == s.st_size,
      let decoded = try? JSONDecoder().decode(TranscriptSettings.self, from: bytes), decoded.valid
    else { warning = "Source settings unreadable. Collection is off."; return }
    settings = decoded
  }

  private func notifyOverview() {
    NotificationCenter.default.post(name: Notification.Name("opsLocalSessionsChanged"), object: nil)
  }

  private func save(_ copy: TranscriptSettings) -> Bool {
    do {
      guard copy.valid else { throw CocoaError(.fileWriteUnknown) }
      let data = try JSONEncoder().encode(copy)
      guard data.count <= 65536 else { throw CocoaError(.fileWriteOutOfSpace) }
      try data.write(to: file, options: .atomic)
      settings = copy
      notifyOverview()
      warning = ""
      return true
    } catch { warning = "Couldn’t save source settings. Check profile permissions."; return false }
  }

  private func stop() {
    generation += 1
    timer?.invalidate()
    timer = nil
    task?.cancel(); task = nil
    result = MetadataResult()
    notifyOverview()
    busy = false; lastAttempt = nil
    Task { await engine.forget() }
  }

  func pause(forget: Bool) {
    stop()
    var copy = forget ? TranscriptSettings() : settings
    copy.enabled = false
    if !save(copy) {
      settings = copy
      notifyOverview()
      warning = "Paused for this session only. The previous setting remains on disk. Retry before quitting."
    }
  }

  func choose() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.allowsMultipleSelection = false
    picker.resolvesAliases = false
    picker.message = "Choose a trusted local \(tool.rawValue) session folder. Enable collection separately."
    picker.prompt = "Select folder"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    guard TranscriptEngine.valid(url) else {
      warning = "Choose an owned local folder, not your home directory or a link."
      return
    }
    var copy = settings
    copy.path = url.path
    copy.enabled = false
    if save(copy) { stop() }
  }

  func enable() {
    guard settings.path != nil else { return }
    var copy = settings
    copy.enabled = true
    if save(copy) { refresh() }
  }
  func interval(_ minutes: Int) {
    var copy = settings; copy.minutes = minutes
    if save(copy) { tick() }
  }
  func rate(_ key: String, _ rate: ManualRate?) -> Bool {
    var copy = settings; copy.rates[key] = rate
    return save(copy)
  }
  func tick() {
    timer?.invalidate()
    timer = nil
    guard settings.enabled, !busy else { return }
    let period = Double(settings.minutes * 60)
    guard let lastAttempt, (0..<period).contains(Date().timeIntervalSince(lastAttempt)) else {
      refresh()
      return
    }
    #if !OPS_TEST
    let wake = Timer(fire: lastAttempt.addingTimeInterval(period), interval: 0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.tick() }
    }
    wake.tolerance = 10
    RunLoop.main.add(wake, forMode: .common)
    timer = wake
    #endif
  }
  func refresh() {
    guard !busy, settings.enabled, let path = settings.path else { return }
    timer?.invalidate()
    timer = nil
    busy = true; lastAttempt = Date()
    generation += 1
    let index = generation
    task = Task {
      guard !Task.isCancelled, generation == index, settings.enabled else { return }
      let next = await engine.scan(folder: URL(fileURLWithPath: path))
      guard !Task.isCancelled, generation == index else { return }
      result = next
      busy = false
      notifyOverview()
      task = nil
      tick()
    }
  }

  func summary(from: Date, to: Date) -> UsageMetadataSummary {
    var summary = UsageMetadataSummary(provider: tool.rawValue)
    let view = SessionTotals(result, rates: settings.rates, from: from, to: to, groupLabels: false)
    summary.sessions = view.sessions.count
    summary.unknownModels = view.unknownModels
    summary.unknownProjects = view.unknownProjects
    let totals = view.all
    summary.events = totals.events
    summary.tokens = totals.input + totals.output
    summary.priced = totals.priced
    summary.estimate = totals.priced == 0 ? nil : totals.estimate
    summary.incomplete = totals.incomplete
    let age = Date().timeIntervalSince(result.updated ?? .distantPast)
    summary.partial = result.partial || !settings.enabled || busy || totals.incomplete > 0 ||
      !(0...Double(settings.minutes * 60 + 120)).contains(age)
    summary.updated = result.updated
    return summary
  }
}


private struct TranscriptPanel: View {
  @State private var tool = TranscriptTool.claude
  let sources: [SessionSource]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Session activity").font(.largeTitle.bold())
        Spacer()
        Picker("Provider", selection: $tool) {
          ForEach(TranscriptTool.allCases) { source in Text(source.rawValue).tag(source) }
        }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
      }
      Text("Optional · Read local session logs for this profile. Only usage fields are decoded. No prompts, answers or tool contents are saved or sent.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let source = sources.first(where: { $0.tool == tool }) {
        SourcePanel(source: source).id(tool)
      }
    }.padding(20)
  }
}

private struct SourcePanel: View {
  @ObservedObject var source: SessionSource
  @State private var hours = 24
  @State private var projects = false
  @State private var search = ""
  @State private var forget = false
  @State private var editing: String?
  @State private var input = ""
  @State private var output = ""

  private var rate: ManualRate? {
    guard let i = Double(input), let o = Double(output) else { return nil }
    let rate = ManualRate(input: i, output: o)
    return rate.valid ? rate : nil
  }

  private var controls: some View {
    GroupBox {
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Text(verbatim: source.settings.path.map { ($0 as NSString).abbreviatingWithTildeInPath }
            ?? "Suggested folder · \(source.tool.hint)").privacySensitive().lineLimit(1).truncationMode(.middle)
          Spacer()
          Button("Choose folder…") { source.choose() }
          if source.settings.path != nil { Button("Forget…") { forget = true } }
        }
        HStack {
          Toggle("Collect while open", isOn: Binding(get: { source.settings.enabled },
            set: { enabled in if enabled { source.enable() } else { source.pause(forget: false) } }))
            .disabled(source.settings.path == nil)
          Spacer()
          Picker("Every", selection: Binding(get: { source.settings.minutes }, set: source.interval)) {
            ForEach([5,15,60], id: \.self) { Text("\($0) min").tag($0) }
          }.fixedSize()
          if source.busy { ProgressView().controlSize(.small) }
          Button("Read now") { source.refresh() }.disabled(!source.settings.enabled || source.busy)
        }
        Text("Use ⇧⌘G in the picker to enter \(source.tool.hint). Pausing clears in-memory results. Folder and rate choices stay until forgotten.")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }.padding(5)
    }
    .alert("Forget this folder and its rates?", isPresented: $forget) {
      Button("Forget", role: .destructive) { source.pause(forget: true); editing = nil }
      Button("Cancel", role: .cancel) {}
    } message: { Text("This stops collection for this provider and clears its settings. Original logs are untouched.") }
  }

  private func pricing(_ name: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("USD per million tokens · \(name)").font(.headline)
      HStack {
        TextField("Input rate", text: $input)
        TextField("Output rate", text: $output)
        Button("Save") { if let rate, source.rate(name, rate) { editing = nil } }.disabled(rate == nil)
        if source.settings.rates[name] != nil {
          Button("Clear rate") { if source.rate(name, nil) { editing = nil } }
        }
        Button("Cancel") { editing = nil }
      }
      Text("Use effective rates, including any cache discounts. This simple estimate applies your current rates to all displayed dates. It is not an invoice.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(10).background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
  }

  private func line(_ item: UsageAggregate) -> some View {
    HStack {
      Text(verbatim: item.id).fontWeight(.medium).privacySensitive().lineLimit(1).truncationMode(.middle)
      Spacer()
      Text(item.events.formatted()).frame(width: 64,alignment:.trailing)
      Text(item.incomplete == item.events ? "—" : item.input.formatted()).frame(width: 102,alignment:.trailing)
      Text(item.incomplete == item.events ? "—" : item.output.formatted()).frame(width: 98,alignment:.trailing)
      Text(item.priced == 0 ? "—" : item.estimate.formatted(.currency(code: "USD").precision(.fractionLength(2...5))))
        .frame(width: 112,alignment:.trailing)
      if !projects {
        Button(source.settings.rates[item.id] == nil ? "Set rate" : "Edit rate") {
          editing = item.id
          input = source.settings.rates[item.id].map { String($0.input) } ?? ""
          output = source.settings.rates[item.id].map { String($0.output) } ?? ""
        }.disabled(item.id == "Unknown model").frame(width: 84)
      }
    }.monospacedDigit().font(.callout).padding(.vertical, 3)
  }

  private func breakdown(_ totals: SessionTotals) -> some View {
    let items = (projects ? totals.byProject : totals.byModel).values
      .filter { search.isEmpty || $0.id.localizedCaseInsensitiveContains(search) }
      .sorted { $0.events == $1.events ? $0.id < $1.id : $0.events > $1.events }
    let all = totals.all
    return VStack(alignment: .leading, spacing: 8) {
      HStack {
        Picker("Group", selection: $projects) {
          Text("Models").tag(false)
          Text("Projects").tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 190)
        TextField("Filter labels", text: $search)
        Picker("Period", selection: $hours) {
          Text("24 hours").tag(24)
          Text("7 days").tag(168)
          Text("30 days").tag(720)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 245)
      }
      Text("\(all.events.formatted()) events · \(totals.sessions.count.formatted()) identified sessions · \(all.incomplete.formatted()) incomplete · \(all.priced.formatted()) priced")
        .font(.headline)
      if totals.unknownModels > 0 || totals.unknownProjects > 0 {
        Text("Unknown model · \(totals.unknownModels.formatted())    Unknown project · \(totals.unknownProjects.formatted())")
          .font(.callout).foregroundStyle(.secondary)
      }
      Text("Totals include only events with both counts. Estimates include only models with rates. Project labels are working-folder names. Equal names are grouped.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if let editing { pricing(editing) }
      HStack {
        Text(projects ? "Project" : "Model")
        Spacer()
        Text("Events").frame(width: 64,alignment:.trailing)
        Text("Input").frame(width: 102,alignment:.trailing)
        Text("Output").frame(width: 98,alignment:.trailing)
        Text("Est. USD").frame(width: 112,alignment:.trailing)
        if !projects { Color.clear.frame(width: 84,height: 1) }
      }.font(.caption.bold()).foregroundStyle(.secondary)
      ScrollView {
        LazyVStack(alignment: .leading,spacing: 5) {
          if items.isEmpty { Text(search.isEmpty ? "No indexed events in this period." : "No matching labels.") }
          ForEach(items) { item in Divider(); line(item) }
        }
      }
    }
  }

  var body: some View {
    let result = source.result
    VStack(alignment: .leading, spacing: 12) {
      controls
      if !source.warning.isEmpty { Text(source.warning).foregroundStyle(.orange) }
      if source.settings.enabled {
        if let stamp = result.updated {
          Text("Last read \(stamp.formatted(date:.abbreviated,time:.standard)) · \(result.files) files · \(result.duplicates) duplicates ignored")
            .font(.callout).foregroundStyle(.secondary)
        }
        if !source.busy && result.partial {
          Text("Partial or unavailable · \(result.skipped) skipped · \(result.malformed) unreadable records · \(result.conflicts) uncertain counts. Check permissions and folder choice.")
            .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
        }
        breakdown(SessionTotals(result, rates: source.settings.rates, hours: hours))
      } else {
        Text("Collection off").font(.headline)
        Text("Choose a session folder and enable collection to see input and output tokens by model or project. No provider login is needed.")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Spacer()
      }
      Text(source.tool == .claude
        ? "Claude Code · One assistant message ID per event. Input includes reported cache reads and cache writes."
        : "Codex · Only last response counts from distinct cumulative checkpoints are counted. Inherited context and repeated totals are not added.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
    }
  }
}

@MainActor
enum UsageMetadata {
  private static var sources: [SessionSource] = []
  private static var window: NSWindow?
  private static var wakeObserver: NSObjectProtocol?

  static func start() {
    guard sources.isEmpty else { return }
    sources = TranscriptTool.allCases.map { SessionSource($0, profile: liveState) }
    #if !OPS_TEST
    for source in sources { source.tick() }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in for source in sources where source.settings.enabled { source.tick() } }
    }
    #endif
  }

  static func overview(hours: Int) -> [UsageMetadataSummary] {
    guard [24,168,720].contains(hours) else { return [] }
    let now = Date()
    return overview(from: now.addingTimeInterval(-Double(hours) * 3600), to: now)
  }

  static func overview(from: Date, to: Date) -> [UsageMetadataSummary] {
    guard from < to else { return [] }
    return sources.filter { $0.settings.enabled }.map { $0.summary(from: from, to: to) }
  }

  static func show() {
    start()
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 840,height: 660),
        styleMask:[.titled,.closable,.resizable,.miniaturizable], backing:.buffered,defer:false)
      panel.title = profileName.map { "Session activity · \($0)" } ?? "Session activity · Ops Local"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      let host = NSHostingView(rootView: TranscriptPanel(sources: sources))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width:740,height:570)
      panel.setContentSize(NSSize(width:840,height:660))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }


  #if OPS_TEST

  private nonisolated static func diskChecks() async throws {
    let fs = FileManager.default
    let dir = fs.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("metadata-" + UUID().uuidString)
    try fs.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fs.removeItem(at: dir) }
    let source = dir.appendingPathComponent(UUID().uuidString + ".jsonl")
    let rotated = dir.appendingPathComponent(UUID().uuidString + ".jsonl")
    let at = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-1))
    let engine = TranscriptEngine(.claude)
    let line = #"{"type":"assistant","timestamp":"\#(at)","sessionId":"synthetic-1","cwd":"/fixture/service","message":{"id":"unique","model":"claude-fixture","usage":{"input_tokens":1024,"output_tokens":40},"content":[{"text":"content-never-saved"}]}}"#
    let data = Data((line + "\n").utf8)
    try data.write(to: source)
    try data.write(to: rotated)
    try Data((line.replacingOccurrences(of:"unique", with:"unexpected")+"\n").utf8)
      .write(to: dir.appendingPathComponent("credentials.jsonl"))
    var first = await engine.scan(folder: dir)
    precondition(first.events.count == 1 && first.files == 2 && first.duplicates == 1 && !first.partial)
    let cached = await engine.scan(folder: dir)
    precondition(first.events == cached.events)
    try fs.removeItem(at: rotated)
    try fs.moveItem(at: source, to: rotated)
    try fs.createSymbolicLink(at: source, withDestinationURL: rotated)
    let moved = await engine.scan(folder: dir)
    precondition(moved.events == cached.events && moved.skipped == 1 && moved.files == 1)
    try fs.removeItem(at: source)
    let pending = line.replacingOccurrences(of: "unique", with: "pending")
    try Data((line + "\n" + pending).utf8).write(to: rotated)
    let torn = await engine.scan(folder: dir)
    precondition(torn.events.count == 1 && torn.malformed == 1 && torn.partial)
    try Data((line + "\n" + pending + "\n").utf8).write(to: rotated)
    first = await engine.scan(folder: dir)
    precondition(first.events.count == 2 && !first.partial)
    let stats = SessionTotals(first, rates: [:], hours: 24)
    precondition(stats.sessions.count == 1 && stats.all.input == 2048 && stats.all.priced == 0)
    let originalDate = try fs.attributesOfItem(atPath: rotated.path)[.modificationDate] as! Date
    let edited = line.replacingOccurrences(of: "1024", with: "3048")
    let replacement = Data((edited + "\n" + pending + "\n").utf8)
    try replacement.write(to: rotated)
    try fs.setAttributes([.modificationDate: originalDate], ofItemAtPath: rotated.path)
    let changed = await engine.scan(folder: dir)
    precondition(SessionTotals(changed, rates: [:], hours: 24).all.input == 4072)
    try fs.setAttributes([.posixPermissions: 0o666], ofItemAtPath: rotated.path)
    let unsafe = await engine.scan(folder: dir)
    precondition(unsafe.skipped == 1 && unsafe.events.isEmpty)
    try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotated.path)
    var huge = Data(repeating: 65, count: 2 * 1024 * 1024 + 1)
    huge.append(10)
    huge.append(data)
    try huge.write(to: rotated)
    let bounded = await engine.scan(folder: dir)
    precondition(bounded.partial && bounded.malformed == 1 && bounded.events.count == 1)
    let handle = try FileHandle(forWritingTo: rotated)
    try handle.truncate(atOffset: 128 * 1024 * 1024 + 1)
    try handle.close()
    let tooBig = await engine.scan(folder: dir)
    precondition(tooBig.skipped == 1 && tooBig.events.isEmpty)
    try fs.removeItem(at: rotated)
    let cleared = await engine.scan(folder: dir)
    precondition(cleared.partial && cleared.events.isEmpty)

    let rollout = dir.appendingPathComponent("rollout-2026-01-01-" + UUID().uuidString + ".jsonl")
    let session = #"{"type":"session_meta","payload":{"id":"synthetic-2","cwd":"/fixture/service"}}"#
    let context = #"{"type":"turn_context","payload":{"model":"gpt-fixture"}}"#
    let event = #"{"type":"event_msg","timestamp":"\#(at)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":9000},"last_token_usage":{"input_tokens":10,"output_tokens":20,"total_tokens":30}}}}"#
    try Data(([session,context,event,event,""].joined(separator:"\n")).utf8).write(to: rollout)
    let codex = TranscriptEngine(.codex)
    let logs = await codex.scan(folder: dir)
    precondition(logs.events.count == 1 && !logs.partial)
    let aggregate = SessionTotals(logs, rates: [:], hours: 24)
    precondition(aggregate.all.input == 10 && aggregate.all.output == 20 && aggregate.sessions.count == 1)
    print("Session log fixture passed real JSONL framing, duplicate rotation, edits, symlink, cache and carried-context checks.")
  }

  static func test() {
    let done = DispatchSemaphore(value: 0)
    Task.detached {
      do { try await diskChecks() } catch { fatalError("Session disk fixture failed") }
      done.signal()
    }
    precondition(done.wait(timeout: .now() + 30) == .success)

    do { try fixtures() } catch { fatalError("Session metadata tests failed: \(error)") }
  }

  private static func fixtures() throws {
    let fs = FileManager.default
    let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fs.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fs.removeItem(at: folder) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let at = ISO8601DateFormatter().string(from: now)
    let message = #"{"type":"assistant","timestamp":"\#(at)","cwd":"/studio/alpha","message":{"id":"private-source-id","model":"claude-test","usage":{"input_tokens":10,"output_tokens":8,"cache_read_input_tokens":2},"content":"fixture-secret-prompt"}}"#
    var claude = TranscriptParser(.claude, now: now)
    claude.add(Data(message.utf8))
    var result = MetadataResult()
    result.merge(claude.file)
    result.merge(claude.file)
    precondition(result.events.count == 1 && result.duplicates == 1)
    let rates = ["claude-test": ManualRate(input: 1, output: 2)]
    let counts = SessionTotals(result, rates: rates, hours: 24, now: now)
    precondition(SessionTotals(result, rates: rates, from: now, to: now.addingTimeInterval(1)).all.events == 1)
    precondition(SessionTotals(result, rates: rates, from: now.addingTimeInterval(-1), to: now).all.events == 0)
    let brief = SessionTotals(result, rates: rates, from: now, to: now.addingTimeInterval(1), groupLabels: false)
    precondition(brief.all.input == counts.all.input && brief.all.output == counts.all.output)
    precondition(brief.byProject.isEmpty && brief.byModel.isEmpty && brief.all.estimate == counts.all.estimate)
    precondition(counts.byProject["alpha"]?.input == 12 && counts.byModel["claude-test"]?.output == 8)
    precondition(counts.all.priced == 1 && abs(counts.all.estimate - 28e-6) < 1e-10)
    precondition(!String(describing: result).contains("fixture-secret-prompt"))
    var codex = TranscriptParser(.codex, now: now)
    let session = #"{"type":"session_meta","payload":{"id":"session-1","cwd":"/studio/beta","instructions":"fixture-secret-prompt"}}"#
    let context = #"{"type":"turn_context","payload":{"model":"gpt-test"}}"#
    let event = #"{"type":"event_msg","timestamp":"\#(at)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":50000000},"last_token_usage":{"input_tokens":101,"output_tokens":4,"total_tokens":105}}}}"#
    for item in [session,context,event,event] { codex.add(Data(item.utf8)) }
    precondition(codex.file.events.count == 1 && codex.file.events.first?.value.pair?.input == 101)
    precondition(codex.file.events.first?.value.project == "beta")
    var retry = TranscriptParser(.codex, now: now)
    let future = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
    for item in [session, context, event.replacingOccurrences(of: at, with: future), event] {
      retry.add(Data(item.utf8))
    }
    precondition(retry.file.malformed == 1 && retry.file.events.count == 1)
    let malformed = message.replacingOccurrences(of: "10,", with: "-5,")
    var invalid = TranscriptParser(.claude, now: now)
    invalid.add(Data(malformed.utf8))
    precondition(invalid.file.events.count == 1 && invalid.file.events.first?.value.pair == nil)
    result.merge(codex.file)
    precondition(SessionTotals(result, rates: rates, hours: 24, now: now).all.priced == 1)
    precondition(SessionTotals(result, rates: rates, hours: 24, now: now.addingTimeInterval(86401)).all.events == 0)
    precondition(!TranscriptTool.claude.recognizes("credentials.jsonl"))
    precondition(!TranscriptTool.codex.recognizes("config.jsonl"))
    precondition(TranscriptTool.codex.recognizes("rollout-date-" + UUID().uuidString + ".jsonl"))
    let source = SessionSource(.claude, profile: folder)
    precondition(!source.settings.enabled)
    precondition(source.rate("claude-test", rates["claude-test"]))
    let data = try Data(contentsOf: folder.appendingPathComponent("usage-claude.json"))
    let saved = String(decoding:data,as:UTF8.self)
    precondition(!saved.contains("fixture-secret-prompt") && !saved.contains("private-source-id") && !saved.contains("alpha"))
    source.pause(forget: true)
    precondition(SessionSource(.claude, profile: folder).settings.rates.isEmpty)
    let file = folder.appendingPathComponent("usage-claude.json")
    let fixture = TranscriptSettings(path: folder.path, enabled: true)
    try JSONEncoder().encode(fixture).write(to: file, options: .atomic)
    let sessionSource = SessionSource(.claude, profile: folder)
    sessionSource.refresh()
    precondition(sessionSource.busy)
    sessionSource.pause(forget: true)
    sessionSource.tick()
    precondition(!sessionSource.busy && sessionSource.result.events.isEmpty && sessionSource.settings.path == nil)
    try Data(repeating: 32, count: 65537).write(to: file)
    let tooLarge = SessionSource(.claude, profile: folder)
    precondition(!tooLarge.settings.enabled && !tooLarge.warning.isEmpty)
    print("Local session metadata passed ID deduplication, redaction, explicit cache counts, inherited totals, pricing, profile and window checks.")
  }
  #endif
}
