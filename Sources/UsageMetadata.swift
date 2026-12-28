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
  var unidentifiedEvents = 0
  var unknownModels = 0
  var unknownProjects = 0
  var tokens: Int64 = 0
  var incomplete = 0
  var partial = false
  var updated: Date?
  var status: String?
  var priced = 0
  var estimate: Double?
}

private enum TranscriptTool: String, CaseIterable, Codable, Identifiable, Sendable {
  case claude = "Claude Code", codex = "Codex", antigravity = "Antigravity CLI"
  var id: String { rawValue }
  var hint: String {
    switch self {
    case .claude: return "~/.claude/projects"
    case .codex: return "~/.codex/sessions"
    case .antigravity: return "~/.gemini/antigravity-cli/brain"
    }
  }
  var filename: String {
    switch self {
    case .claude: return "usage-claude.json"
    case .codex: return "usage-codex.json"
    case .antigravity: return "usage-antigravity.json"
    }
  }
  func recognizes(_ name: String) -> Bool {
    guard name.hasSuffix(".jsonl") else { return false }
    let stem = String(name.dropLast(6))
    switch self {
    case .antigravity: return stem == "transcript" || stem == "transcript_full"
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

private struct FolderIdentity: Codable, Equatable, Sendable {
  let device: dev_t
  let inode: ino_t
  init(_ s: stat) { device = s.st_dev; inode = s.st_ino }
}

private struct TranscriptSettings: Codable, Sendable {
  var path: String?
  var identity: FolderIdentity?
  var enabled = false
  var minutes = 15
  var rates: [String: ManualRate] = [:]
  var valid: Bool {
    [5, 15, 60].contains(minutes) && (path == nil) == (identity == nil) && (!enabled || path != nil) &&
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

// Each transcript variant can supply just one counter. Keep both fields
// independent until every overlapping value has been checked.
private struct PlannerCounters: Equatable, Sendable {
  let input, output: Int64?
  var valid: Bool { [input, output].compactMap { $0 }.allSatisfy { (0...1_000_000_000).contains($0) } }
  var pair: UsagePair? { UsagePair(input, output) }
  func conflicts(with other: Self) -> Bool {
    (input != nil && other.input != nil && input != other.input)
      || (output != nil && other.output != nil && output != other.output)
  }
}

private struct MetadataEvent: Equatable, Sendable {
  let at: Date
  let model, project: String?
  let session: MetadataID?
  let pair: UsagePair?
  var conflicted = false
  var planner: PlannerCounters?

  // A later duplicate must never revive an ambiguous count.
  func merging(_ other: Self) -> Self {
    var combined = planner ?? other.planner
    var inconsistent = false
    if let planner, let extra = other.planner {
      inconsistent = planner.conflicts(with: extra)
      combined = PlannerCounters(input: planner.input ?? extra.input, output: planner.output ?? extra.output)
    }
    let incompatible = inconsistent || (combined != nil && at != other.at)
      || (pair != nil && other.pair != nil && pair != other.pair)
      || (model != nil && other.model != nil && model != other.model)
      || (session != nil && other.session != nil && session != other.session)
      || (project != nil && other.project != nil && project != other.project)
    if conflicted || other.conflicted || incompatible {
      return Self(at: min(at, other.at), model: nil, project: nil, session: nil, pair: nil, conflicted: true)
    }
    return Self(at: min(at, other.at), model: model ?? other.model, project: project ?? other.project,
                session: session ?? other.session, pair: combined?.pair ?? pair ?? other.pair,
                planner: combined)
  }
}

private struct PlannerStep: Decodable {
  let type: String
  let source, status, created_at, model: String?
  let step_index: Int32?
  // These are independent reported counters. Cache reads can exceed input,
  // and reasoning or total fields need not be subsets or sums of this pair.
  let input_tokens, output_tokens: Int64?
  var counters: PlannerCounters { PlannerCounters(input: input_tokens, output: output_tokens) }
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
    let cache_creation: CacheWrites?
    struct CacheWrites: Decodable {
      let ephemeral_5m_input_tokens, ephemeral_1h_input_tokens: Int64?
    }
    var claude: (pair: UsagePair?, conflict: Bool) {
      let split = [cache_creation?.ephemeral_5m_input_tokens, cache_creation?.ephemeral_1h_input_tokens].compactMap { $0 }
      let reported = [input_tokens, output_tokens, cache_read_input_tokens, cache_creation_input_tokens].compactMap { $0 }
      guard (split + reported).allSatisfy({ (0...1_000_000_000).contains($0) }) else { return (nil, true) }
      let writes = split.isEmpty ? cache_creation_input_tokens : split.reduce(0, +)
      guard cache_creation_input_tokens == nil || writes == cache_creation_input_tokens else { return (nil, true) }
      // Missing counts may be filled by another copy. Contradictions must stick.
      guard let input = input_tokens, let output = output_tokens else { return (nil, false) }
      let pair = UsagePair(input + (cache_read_input_tokens ?? 0) + (writes ?? 0), output)
      return (pair, pair == nil)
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
  private var priorDelta: Int64?
  private let plannerSession: String?
  init(_ tool: TranscriptTool, now: Date, plannerSession: String? = nil) {
    source = tool
    self.now = now
    self.plannerSession = plannerSession
  }

  mutating func broken() {
    file.malformed += 1
    session = nil
    model = nil
    cwd = nil
    prior = nil
    priorDelta = nil
  }

  mutating func add(_ bytes: Data) {
    if bytes.isEmpty { return }
    if source == .antigravity {
      guard let step = try? decoder.decode(PlannerStep.self, from: bytes) else { broken(); return }
      guard step.type == "PLANNER_RESPONSE", step.status == "DONE", step.source == "MODEL" else { return }
      guard let plannerSession, let index = step.step_index, index >= 0 else { broken(); return }
      session = plannerSession
      record(key: "\(plannerSession):\(index)", timestamp: step.created_at,
             eventModel: label(step.model, model: true), project: nil, counts: step.counters.pair,
             conflict: !step.counters.valid, planner: step.counters)
      return
    }
    guard let line = try? decoder.decode(TranscriptLine.self, from: bytes) else { broken(); return }
    let key: String
    let eventModel, project: String?
    let counts: UsagePair?
    var checkpoint: Int64?
    var conflict = false
    switch source {
    case .antigravity: return
    case .claude:
      guard line.type == "assistant", line.message?.model != "<synthetic>" else { return }
      guard let message = line.message, let id = message.id, !id.isEmpty, id.utf8.count <= 256 else {
        file.malformed += 1; return
      }
      key = id
      session = label(line.session)
      eventModel = label(message.model, model: true)
      project = workspace(line.cwd)
      (counts, conflict) = message.usage?.claude ?? (nil, false)
    case .codex:
      guard let p = line.payload else {
        if ["session_meta", "turn_context", "event_msg"].contains(line.type) { broken() }
        return
      }
      if line.type == "session_meta" {
        guard let id = label(p.session_id ?? p.id), p.id == nil || p.id == id else { broken(); return }
        session = id
        cwd = workspace(p.cwd)
        model = nil
        prior = nil
        priorDelta = nil
        return
      }
      if line.type == "turn_context" {
        model = label(p.model, model: true)
        if p.cwd != nil { cwd = workspace(p.cwd) }
        return
      }
      guard line.type == "event_msg", p.type == "token_count", let info = p.info else { return }
      guard let session, let total = info.total_token_usage?.total_tokens, total > 0 else {
        broken(); return
      }
      // Do not let a future or corrupt line suppress a later valid checkpoint.
      checkpoint = total
      key = "\(session):\(total)"
      eventModel = model
      project = cwd
      // Cumulative snapshots may include inherited context. Count only the
      // latest explicit response, never the running total or its carried seed.
      let last = info.last_token_usage
      // A decreasing checkpoint must not lower the baseline. Advance past
      // an inconsistent increase so the next consistent response can recover.
      if let previous = prior {
        let expected = previous == total ? priorDelta : total - previous
        conflict = total < previous
        if let expected, let reported = last?.total_tokens, reported != expected { conflict = true }
        checkpoint = max(previous, total)
      }
      let valid = last?.codex
      if let n = last?.total_tokens, n > total || valid == nil { conflict = true }
      counts = conflict ? nil : valid
    }
    record(key: key, timestamp: line.timestamp, eventModel: eventModel, project: project,
           counts: counts, checkpoint: checkpoint, conflict: conflict)
  }

  private mutating func record(key: String, timestamp: String?, eventModel: String?, project: String?,
                               counts: UsagePair?, checkpoint: Int64? = nil, conflict: Bool = false,
                               planner: PlannerCounters? = nil) {
    guard let raw = timestamp, (20...64).contains(raw.utf8.count),
          raw.hasSuffix("Z") || raw.suffix(6).first == "+" || raw.suffix(6).first == "-",
          let at = precise.date(from: raw) ?? simple.date(from: raw),
          at <= now else { broken(); return }
    if let checkpoint, prior != checkpoint {
      // A repeated snapshot may supply missing counts. Keep its original delta.
      priorDelta = prior.map { checkpoint - $0 }
      prior = checkpoint
    }
    guard now.timeIntervalSince(at) <= 30 * 86400 else { return }
    let id = SHA256.hash(data: Data(key.utf8))
    let sid = session.map { SHA256.hash(data: Data($0.utf8)) }
    let event = MetadataEvent(at: at, model: eventModel, project: project, session: sid, pair: counts,
                              conflicted: conflict, planner: planner)
    if let old = file.events[id] {
      let merged = old.merging(event)
      if merged.conflicted && !old.conflicted { file.uncertain += 1 }
      file.events[id] = merged
    } else {
      if conflict { file.uncertain += 1 }
      file.events[id] = event
    }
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
  var status: String?
  var incomplete = false
  // Unreadable files or rows may affect any range. Known event gaps only
  // affect the period containing that event. Diagnostics cover the full scan.
  var scanGaps: Bool { files == 0 || events.isEmpty || skipped > 0 || malformed > 0 }
  var partial: Bool { scanGaps || incomplete || conflicts > 0 }

  mutating func finishCoverage() {
    incomplete = events.values.contains { $0.pair == nil || $0.session == nil }
  }

  func expires(minutes: Int) -> Date? {
    updated?.addingTimeInterval(Double(minutes * 60 + 120))
  }

  func scanStatus(at now: Date, minutes: Int, busy: Bool) -> String? {
    if busy { return "Scanning" }
    guard let updated else { return status ?? "Waiting for a scan" }
    guard let end = expires(minutes: minutes), updated <= now, now < end else { return "Scan stale" }
    return status
  }

  mutating func merge(_ file: FileUsage) {
    files += 1
    malformed += file.malformed
    conflicts += file.uncertain
    for (key, event) in file.events {
      if let prior = events[key] {
        duplicates += 1
        let merged = prior.merging(event)
        if merged.conflicted && !prior.conflicted && !event.conflicted { conflicts += 1 }
        events[key] = merged
      } else { events[key] = event }
    }
  }
}

private actor TranscriptEngine {
  private struct CacheKey: Hashable {
    let stamp: SourceStamp
    let plannerSession: String?
  }
  private var cache: [CacheKey: FileUsage] = [:]
  private var root: String?
  private var cacheTime: Date?
  private let tool: TranscriptTool
  init(_ tool: TranscriptTool) { self.tool = tool }
  func forget() { cache = [:]; root = nil; cacheTime = nil }

  static func identity(_ folder: URL) -> FolderIdentity? {
    let path = folder.path
    var s = stat()
    guard folder.isFileURL, path.hasPrefix("/"), path != "/", path.utf8.count <= 4096,
      path != FileManager.default.homeDirectoryForCurrentUser.path,
      folder.resolvingSymlinksInPath().path == path,
      lstat(path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR, s.st_uid == geteuid(),
      s.st_mode & 0o022 == 0, s.st_flags & UInt32(SF_DATALESS) == 0,
      (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    else { return nil }
    return FolderIdentity(s)
  }

  private func read(_ path: String, rootFD: Int32, plannerSession: String?, stamp: SourceStamp, now: Date,
                    deadline: ContinuousClock.Instant, limit: Int) -> FileUsage? {
    guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
    let fd = openat(rootFD, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var s = stat()
    guard fstat(fd, &s) == 0, SourceStamp(s) == stamp, s.st_uid == geteuid(), s.st_mode & 0o022 == 0,
      s.st_nlink == 1, s.st_mode & S_IFMT == S_IFREG, s.st_flags & UInt32(SF_DATALESS) == 0
    else { return nil }

    var parser = TranscriptParser(tool, now: now, plannerSession: plannerSession)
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

  func scan(folder: URL, expected: FolderIdentity, now: Date = Date()) -> MetadataResult {
    guard !Task.isCancelled else { forget(); return MetadataResult(skipped: 1) }
    let deadline = ContinuousClock.now + .seconds(10)
    var result = MetadataResult()
    // A backward jump can bring events excluded by the old 30-day cutoff
    // back into range even when every cached event is still valid.
    if root != folder.path || (cacheTime.map { now < $0 } ?? false) {
      forget()
      root = folder.path
    }
    let fs = FileManager.default
    let unavailable = MetadataResult(skipped: 1, status: "Folder unavailable or replaced. Choose it again.")
    guard Self.identity(folder) == expected else { forget(); return unavailable }
    let rootFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard rootFD >= 0 else { forget(); return unavailable }
    defer { close(rootFD) }
    var rootStat = stat()
    guard fstat(rootFD, &rootStat) == 0, FolderIdentity(rootStat) == expected else {
      forget(); return unavailable
    }
    var hadErrors = false
    guard let items = fs.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: tool == .antigravity ? [.skipsPackageDescendants] : [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in hadErrors = true; return !Task.isCancelled && ContinuousClock.now < deadline }) else {
      forget(); return unavailable
    }
    var candidates: [(String, SourceStamp, String?)] = []
    var count = 0
    for case let url as URL in items {
      count += 1
      if count > 24_000 || Task.isCancelled || ContinuousClock.now >= deadline {
        result.skipped += 1; break
      }
      if items.level > 9 { if url.hasDirectoryPath { items.skipDescendants() }; result.skipped += 1; continue }
      let parts = url.pathComponents.suffix(items.level)
      guard !parts.isEmpty, !parts.contains(".."), !parts.contains("/") else {
        if url.hasDirectoryPath { items.skipDescendants() }; result.skipped += 1; continue
      }
      var plannerSession: String?
      if tool == .antigravity {
        // Only descend into <UUID>/.system_generated/logs, including the hidden directory.
        guard let id = parts.first.flatMap({ UUID(uuidString: $0) }),
              items.level <= 4,
              parts.dropFirst().prefix(2).elementsEqual([".system_generated", "logs"].prefix(items.level - 1))
        else { if url.hasDirectoryPath { items.skipDescendants() }; continue }
        plannerSession = id.uuidString
      }
      let relative = parts.joined(separator: "/")
      var s = stat()
      if fstatat(rootFD, relative, &s, AT_SYMLINK_NOFOLLOW) != 0 || s.st_dev != expected.device || s.st_mode & S_IFMT == S_IFLNK || s.st_flags & UInt32(SF_DATALESS) != 0 {
        if url.hasDirectoryPath { items.skipDescendants() }
        result.skipped += 1
        continue
      }
      if s.st_mode & S_IFMT == S_IFDIR {
        if tool == .antigravity && items.level >= 4 { items.skipDescendants(); continue }
        if s.st_uid != geteuid() || s.st_mode & 0o022 != 0 || (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) != true {
          items.skipDescendants(); result.skipped += 1
        }
        continue
      }
      guard (tool != .antigravity || items.level == 4), tool.recognizes(url.lastPathComponent) else { continue }
      guard s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(), s.st_mode & 0o022 == 0, s.st_nlink == 1, s.st_size > 0
      else { result.skipped += 1; continue }
      let stamp = SourceStamp(s)
      if Double(stamp.seconds) + 1 >= now.timeIntervalSince1970 - 30 * 86400 {
        candidates.append((relative, stamp, plannerSession))
      }
    }
    if hadErrors { result.skipped += 1 }
    candidates.sort { $0.1.seconds == $1.1.seconds ? $0.0 < $1.0 : $0.1.seconds > $1.1.seconds }
    result.skipped += max(0, candidates.count - 4096)
    var fresh: [CacheKey: FileUsage] = [:]
    var bytes: Int64 = 128 * 1024 * 1024
    var slots = 100_000
    for (relative, stamp, plannerSession) in candidates.prefix(4096) {
      if Task.isCancelled { forget(); return MetadataResult(skipped: 1) }
      guard ContinuousClock.now < deadline else { result.skipped += 1; break }
      let key = CacheKey(stamp: stamp, plannerSession: plannerSession)
      if let old = cache[key], old.events.count <= slots,
         old.malformed == 0, old.events.values.allSatisfy({
           (0...2_592_000).contains(now.timeIntervalSince($0.at))
         }) {
        fresh[key] = old
        slots -= old.events.count
        result.merge(old)
      } else if bytes >= stamp.size, slots > 0, ContinuousClock.now < deadline {
        bytes -= stamp.size
        guard let file = read(relative, rootFD: rootFD, plannerSession: plannerSession, stamp: stamp, now: now, deadline: deadline, limit: slots) else {
          result.skipped += 1
          continue
        }
        fresh[key] = file
        slots -= file.events.count
        result.merge(file)
      } else { result.skipped += 1 }
    }
    guard Self.identity(folder) == expected else { forget(); return unavailable }
    if result.files == 0 {
      result.status = result.skipped == 0 ? "No recent logs found. Check the selected folder." : "No readable logs. Check folder access."
    } else if result.events.isEmpty {
      result.status = result.malformed == 0 ? "No supported events in the last 30 days." : "No usable events. Some records were unreadable."
    }
    result.finishCoverage()
    cache = fresh
    cacheTime = now
    if result.files > 0 { result.updated = now }
    return result
  }
}


private struct UsageAggregate: Identifiable {
  let id: String
  var events = 0, incomplete = 0, priced = 0
  var input: Int64 = 0, output: Int64 = 0
  var estimate = 0.0
  var displayedEstimate: String {
    guard priced > 0, priced <= events, estimate.isFinite, estimate >= 0 else { return "—" }
    if estimate > 0 && estimate < 0.01 { return "<$0.01" }
    return estimate.formatted(.currency(code: "USD"))
  }
  var pricingCoverage: String? {
    guard priced > 0 && priced < events else { return nil }
    return "\(priced)/\(events) priced"
  }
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
  var unknownModels = 0, unknownProjects = 0, unidentifiedEvents = 0, conflicts = 0
  var partial: Bool { scanGaps || all.incomplete > 0 || unidentifiedEvents > 0 }
  private let scanGaps: Bool
  var byModel = [String:UsageAggregate]()
  var byProject = [String:UsageAggregate]()
  init(_ result: MetadataResult, rates: [String: ManualRate], hours: Int, now: Date = Date()) {
    self.init(result, rates: rates, from: now.addingTimeInterval(-Double(hours) * 3600),
      to: Date(timeIntervalSinceReferenceDate: now.timeIntervalSinceReferenceDate.nextUp))
  }
  init(_ result: MetadataResult, rates: [String: ManualRate], from start: Date, to end: Date,
       groupLabels: Bool = true) {
    scanGaps = result.scanGaps
    for event in result.events.values where event.at >= start && event.at < end {
      all.add(event, rates: rates)
      if let session = event.session { sessions.insert(session) } else { unidentifiedEvents += 1 }
      if event.conflicted { conflicts += 1 }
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
  @Published private(set) var unsavedStop = false
  private var task: Task<Void,Never>?
  private var generation = 0
  private var lastAttempt: Date?
  private var timer: Timer?

  init(_ source: TranscriptTool, profile: URL) {
    tool = source
    engine = TranscriptEngine(source)
    file = profile.appendingPathComponent(source.filename)
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    guard fd >= 0 else { warning = "Couldn’t read source settings. Choose the folder again."; return }
    defer { close(fd) }
    var s = stat()
    guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
      s.st_mode & S_IFMT == S_IFREG, s.st_mode & 0o077 == 0, (1...65536).contains(s.st_size),
      let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65536),
      bytes.count == s.st_size,
      var decoded = try? JSONDecoder().decode(TranscriptSettings.self, from: bytes)
    else { warning = "Source settings unreadable. Collection is off."; return }
    if decoded.path != nil && decoded.identity == nil {
      decoded.enabled = false
      decoded.path = nil
      warning = "Choose the folder again to confirm its identity. Collection is off."
    }
    guard decoded.valid else { warning = "Source settings unreadable. Collection is off."; return }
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
      unsavedStop = false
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
      unsavedStop = true
      warning = "Paused for this session only. The previous setting remains on disk. Retry before quitting."
    }
  }

  func retryStop() {
    guard unsavedStop, !settings.enabled else { return }
    _ = save(settings)
  }

  func choose() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.allowsMultipleSelection = false
    picker.resolvesAliases = false
    // Suggest only after Choose folder. Validate the actual selection again below.
    let suggested = URL(fileURLWithPath: (tool.hint as NSString).expandingTildeInPath, isDirectory: true)
    if TranscriptEngine.identity(suggested) != nil { picker.directoryURL = suggested }
    picker.message = "Choose a trusted local \(tool.rawValue) session folder. Enable collection separately."
    picker.prompt = "Select folder"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    guard let identity = TranscriptEngine.identity(url) else {
      warning = "Choose an owned local folder, not your home directory or a link."
      return
    }
    var copy = settings
    copy.path = url.path
    copy.identity = identity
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
    let now = Date()
    guard let lastAttempt, (0..<period).contains(now.timeIntervalSince(lastAttempt)),
          result.updated.map({ $0 <= now }) ?? true else {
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
    guard !busy, settings.enabled, let path = settings.path, let identity = settings.identity else { return }
    timer?.invalidate()
    timer = nil
    busy = true; lastAttempt = Date()
    generation += 1
    let index = generation
    task = Task {
      guard !Task.isCancelled, generation == index, settings.enabled else { return }
      let next = await engine.scan(folder: URL(fileURLWithPath: path), expected: identity)
      guard !Task.isCancelled, generation == index else { return }
      result = next
      busy = false
      notifyOverview()
      task = nil
      tick()
    }
    notifyOverview()
  }

  func summary(from: Date, to: Date) -> UsageMetadataSummary {
    result.summary(provider: tool.rawValue, settings: settings, busy: busy, from: from, to: to, at: Date())
  }
}

private extension MetadataResult {
  func summary(provider: String, settings: TranscriptSettings, busy: Bool,
               from: Date, to: Date, at now: Date) -> UsageMetadataSummary {
    var summary = UsageMetadataSummary(provider: provider)
    summary.updated = updated
    summary.status = settings.enabled
      ? scanStatus(at: now, minutes: settings.minutes, busy: busy) : "Paused"
    // Revoked or stale indexes must not contribute counts or prices, even
    // when a caller forgets to inspect the source status.
    guard summary.status == nil else {
      summary.partial = true
      return summary
    }
    let view = SessionTotals(self, rates: settings.rates, from: from, to: to, groupLabels: false)
    summary.sessions = view.sessions.count
    summary.unidentifiedEvents = view.unidentifiedEvents
    summary.unknownModels = view.unknownModels
    summary.unknownProjects = view.unknownProjects
    let totals = view.all
    summary.events = totals.events
    summary.tokens = totals.input + totals.output
    summary.priced = totals.priced
    summary.estimate = totals.priced == 0 ? nil : totals.estimate
    summary.incomplete = totals.incomplete
    summary.partial = view.partial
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
        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 380)
        Button("Gemini CLI…") { GeminiSessions.show() }
          .fixedSize()
          .help("Open Gemini CLI sessions for this profile")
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
      VStack(alignment: .trailing, spacing: 1) {
        Text(item.displayedEstimate)
        if let coverage = item.pricingCoverage {
          Text(coverage).font(.caption).foregroundStyle(.secondary)
        }
      }.frame(width: 112, alignment: .trailing)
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
      if totals.unidentifiedEvents > 0 || all.incomplete > 0 {
        Text("Partial · \(totals.unidentifiedEvents.formatted()) missing session IDs · \(all.incomplete.formatted()) missing token counts · \(totals.conflicts.formatted()) conflicts")
          .font(.callout).foregroundStyle(.orange)
      }
      if totals.unknownModels > 0 || totals.unknownProjects > 0 {
        Text("Unknown model · \(totals.unknownModels.formatted())    Unknown project · \(totals.unknownProjects.formatted())")
          .font(.callout).foregroundStyle(.secondary)
      }
      Text("Tokens require both counts. Estimates use current rates for all dates and omit unpriced events. Project labels are working-folder names. Equal names are grouped.")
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
      if source.unsavedStop {
        HStack {
          Text("Paused for this session. Saved settings may resume on launch.").foregroundStyle(.orange)
          Button("Retry saving off") { source.retryStop() }
        }
      } else if !source.warning.isEmpty { Text(source.warning).foregroundStyle(.orange) }
      if source.settings.enabled {
        if let stamp = result.updated {
          Text("Last read \(stamp.formatted(date:.abbreviated,time:.standard)) · \(result.files) files · \(result.duplicates) duplicates ignored")
            .font(.callout).foregroundStyle(.secondary)
        }
        // Re-evaluate at expiry even when a scheduled scan never arrives.
        // Use wall time directly so a rollback cannot validate a future read.
        let minutes = source.settings.minutes
        let dates = [Date.distantPast, result.expires(minutes: minutes)].compactMap { $0 }
        TimelineView(.explicit(dates)) { _ in
          let now = Date()
          VStack(alignment: .leading, spacing: 8) {
            if let status = result.scanStatus(at: now, minutes: minutes, busy: source.busy) {
              Text(status).foregroundStyle(source.busy ? Color.secondary : .orange)
                .fixedSize(horizontal: false, vertical: true)
              Spacer()
            } else {
              if result.scanGaps {
                Text("Partial · \(result.skipped) skipped · \(result.malformed) unreadable records. Check permissions and folder choice.")
                  .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
              }
              breakdown(SessionTotals(result, rates: source.settings.rates, hours: hours, now: now))
            }
          }
        }
      } else {
        Text("Collection off").font(.headline)
        Text("Choose a session folder and enable collection to see input and output tokens by model or project. No provider login is needed.")
          .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Spacer()
      }
      Text(source.tool == .antigravity
        ? "Antigravity CLI · Completed model steps only. Cache and reasoning are never added separately. Project labels are unavailable."
        : source.tool == .claude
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
  private static var clockObserver: NSObjectProtocol?

  static func start() {
    guard sources.isEmpty else { return }
    sources = TranscriptTool.allCases.map { SessionSource($0, profile: liveState) }
    #if !OPS_TEST
    for source in sources { source.tick() }
    clockObserver = NotificationCenter.default.addObserver(
      forName: .NSSystemClockDidChange, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in
        for source in sources where source.settings.enabled {
          source.objectWillChange.send()
          source.tick()
        }
        NotificationCenter.default.post(name: Notification.Name("opsLocalSessionsChanged"), object: nil)
      }
    }
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in for source in sources where source.settings.enabled { source.tick() } }
    }
    #endif
  }

  // Read only already-published state. Never launch a scan from diagnostics.
  static func healthSummary() -> String {
    guard !sources.isEmpty else { return "Not initialized" }
    return sources.map { source in
      let name = source.tool.rawValue + " · "
      if source.unsavedStop { return name + "Pause not saved" }
      if !source.warning.isEmpty { return name + "Check settings" }
      guard source.settings.enabled else { return name + "Off" }
      if let status = source.result.scanStatus(at: Date(), minutes: source.settings.minutes, busy: source.busy) {
        return name + status
      }
      return name + (source.result.partial ? "Partial scan" : "Scan complete")
    }.joined(separator: " • ")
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
    let identity = TranscriptEngine.identity(dir)!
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
    var first = await engine.scan(folder: dir, expected: identity)
    precondition(first.events.count == 1 && first.files == 2 && first.duplicates == 1 && !first.partial)
    let cached = await engine.scan(folder: dir, expected: identity)
    precondition(first.events == cached.events)
    try fs.removeItem(at: rotated)
    try fs.moveItem(at: source, to: rotated)
    try fs.createSymbolicLink(at: source, withDestinationURL: rotated)
    let moved = await engine.scan(folder: dir, expected: identity)
    precondition(moved.events == cached.events && moved.skipped == 1 && moved.files == 1)
    try fs.removeItem(at: source)
    let pending = line.replacingOccurrences(of: "unique", with: "pending")
    try Data((line + "\n" + pending).utf8).write(to: rotated)
    let torn = await engine.scan(folder: dir, expected: identity)
    precondition(torn.events.count == 1 && torn.malformed == 1 && torn.partial)
    try Data((line + "\n" + pending + "\n").utf8).write(to: rotated)
    first = await engine.scan(folder: dir, expected: identity)
    precondition(first.events.count == 2 && !first.partial)
    let stats = SessionTotals(first, rates: [:], hours: 24)
    precondition(stats.sessions.count == 1 && stats.all.input == 2048 && stats.all.priced == 0)
    // Same file and stamp across scans. Only the old event crosses the
    // retention boundary. A warm index must agree with a clean parse.
    let clock = Date()
    let old = ISO8601DateFormatter().string(from: clock.addingTimeInterval(-29 * 86400))
    let twoAges = line + "\n" + pending.replacingOccurrences(of: at, with: old) + "\n"
    try Data(twoAges.utf8).write(to: rotated)
    let advanced = await engine.scan(folder: dir, expected: identity, now: clock.addingTimeInterval(2 * 86400))
    let restored = await engine.scan(folder: dir, expected: identity, now: clock)
    let clean = await TranscriptEngine(.claude).scan(folder: dir, expected: identity, now: clock)
    precondition(advanced.events.count == 1 && restored.events.count == 2 && restored.events == clean.events)
    try Data((line + "\n" + pending + "\n").utf8).write(to: rotated)
    let originalDate = try fs.attributesOfItem(atPath: rotated.path)[.modificationDate] as! Date
    let edited = line.replacingOccurrences(of: "1024", with: "3048")
    let replacement = Data((edited + "\n" + pending + "\n").utf8)
    try replacement.write(to: rotated)
    try fs.setAttributes([.modificationDate: originalDate], ofItemAtPath: rotated.path)
    let changed = await engine.scan(folder: dir, expected: identity)
    precondition(SessionTotals(changed, rates: [:], hours: 24).all.input == 4072)
    try fs.setAttributes([.posixPermissions: 0o666], ofItemAtPath: rotated.path)
    let unsafe = await engine.scan(folder: dir, expected: identity)
    precondition(unsafe.skipped == 1 && unsafe.events.isEmpty)
    try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotated.path)
    var huge = Data(repeating: 65, count: 2 * 1024 * 1024 + 1)
    huge.append(10)
    huge.append(data)
    try huge.write(to: rotated)
    let bounded = await engine.scan(folder: dir, expected: identity)
    precondition(bounded.partial && bounded.malformed == 1 && bounded.events.count == 1)
    let handle = try FileHandle(forWritingTo: rotated)
    try handle.truncate(atOffset: 128 * 1024 * 1024 + 1)
    try handle.close()
    let tooBig = await engine.scan(folder: dir, expected: identity)
    precondition(tooBig.skipped == 1 && tooBig.events.isEmpty)
    try fs.removeItem(at: rotated)
    let cleared = await engine.scan(folder: dir, expected: identity)
    precondition(cleared.partial && cleared.events.isEmpty)

    let rollout = dir.appendingPathComponent("rollout-2026-01-01-" + UUID().uuidString + ".jsonl")
    let session = #"{"type":"session_meta","payload":{"id":"synthetic-2","cwd":"/fixture/service"}}"#
    let context = #"{"type":"turn_context","payload":{"model":"gpt-fixture"}}"#
    let event = #"{"type":"event_msg","timestamp":"\#(at)","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":9000},"last_token_usage":{"input_tokens":10,"output_tokens":20,"total_tokens":30}}}}"#
    try Data(([session,context,event,event,""].joined(separator:"\n")).utf8).write(to: rollout)
    let codex = TranscriptEngine(.codex)
    let logs = await codex.scan(folder: dir, expected: identity)
    precondition(logs.events.count == 1 && !logs.partial)
    let aggregate = SessionTotals(logs, rates: [:], hours: 24)
    precondition(aggregate.all.input == 10 && aggregate.all.output == 20 && aggregate.sessions.count == 1)
    let planner = TranscriptEngine(.antigravity)
    let logsDir = dir.appendingPathComponent(UUID().uuidString + "/.system_generated/logs")
    try fs.createDirectory(at: logsDir, withIntermediateDirectories: true)
    let step = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\#(at)","step_index":7,"model":"gemini-fixture","input_tokens":10,"cache_read_tokens":2,"output_tokens":5,"reasoning_tokens":1,"total_tokens":15,"content":"never-retained"}"#
    let stepData = Data((step + "\n").utf8)
    let twin = logsDir.appendingPathComponent("transcript_full.jsonl")
    try stepData.write(to: twin)
    let pendingStep = step.replacingOccurrences(of: "DONE", with: "PENDING").replacingOccurrences(of: ":7,", with: ":8,")
    try Data((step + "\n" + pendingStep + "\n").utf8).write(to: logsDir.appendingPathComponent("transcript.jsonl"))
    try stepData.write(to: dir.appendingPathComponent("transcript.jsonl"))
    let report = await planner.scan(folder: dir, expected: identity)
    precondition(report.events.count == 1 && report.files == 2 && report.duplicates == 1 && !report.partial)
    precondition(report.events.first?.value.pair == UsagePair(10, 5) && !String(describing: report).contains("never-retained"))
    try Data((step.replacingOccurrences(of: ":10,", with: ":11,").replacingOccurrences(of: ":15,", with: ":16,") + "\n").utf8).write(to: twin)
    let ambiguous = await planner.scan(folder: dir, expected: identity)
    precondition(ambiguous.conflicts == 1 && ambiguous.partial && ambiguous.events.first?.value.pair == nil)
    let independent = step.replacingOccurrences(of: #""cache_read_tokens":2"#, with: #""cache_read_tokens":20"#)
      .replacingOccurrences(of: #""reasoning_tokens":1"#, with: #""reasoning_tokens":9"#)
      .replacingOccurrences(of: #""total_tokens":15"#, with: #""total_tokens":44"#)
    let noModel = independent.replacingOccurrences(of: #""model":"gemini-fixture","#, with: "")
    let noCounts = step.replacingOccurrences(of: #""input_tokens":10,"#, with: "")
    let short = logsDir.appendingPathComponent("transcript.jsonl")
    try Data((noModel + "\n").utf8).write(to: twin)
    try Data((noCounts + "\n").utf8).write(to: short)
    let joined = await planner.scan(folder: dir, expected: identity)
    let plannerRates = ["gemini-fixture": ManualRate(input: 1, output: 2)]
    let matched = SessionTotals(joined, rates: plannerRates, hours: 24).all
    precondition(!joined.partial && matched.priced == 1 && matched.input == 10 && matched.output == 5)
    let onlyInput = step.replacingOccurrences(of: #""output_tokens":5,"#, with: "")
    for n in [99, -1] {
      let bad = onlyInput.replacingOccurrences(of: ":10,", with: ":\(n),")
      try Data((bad + "\n").utf8).write(to: short)
      let collision = await planner.scan(folder: dir, expected: identity)
      precondition(collision.partial && collision.events.first?.value.pair == nil)
    }
    try Data((onlyInput + "\n").utf8).write(to: twin)
    try Data((noCounts + "\n").utf8).write(to: short)
    let stitched = await planner.scan(folder: dir, expected: identity)
    precondition(!stitched.partial && stitched.events.first?.value.pair == UsagePair(10, 5))
    try Data((noModel + "\n").utf8).write(to: twin)
    let earlier = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
    try Data((noCounts.replacingOccurrences(of: at, with: earlier) + "\n").utf8).write(to: short)
    let differentTime = await planner.scan(folder: dir, expected: identity)
    precondition(differentTime.partial && differentTime.conflicts == 1)
    precondition(SessionTotals(differentTime, rates: plannerRates, hours: 24).all.priced == 0)
    try stepData.write(to: short)
    let repaired = await planner.scan(folder: dir, expected: identity)
    precondition(!repaired.partial && repaired.events.count == 1)
    let original = dir.appendingPathExtension("original")
    try fs.moveItem(at: dir, to: original)
    defer { try? fs.removeItem(at: original) }
    try fs.createDirectory(at: dir, withIntermediateDirectories: false)
    try data.write(to: source)
    let swapped = await engine.scan(folder: dir, expected: identity)
    precondition(swapped.events.isEmpty && swapped.status != nil && swapped.updated == nil)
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

  private static func coverageChecks(_ now: Date) {
    let key = SHA256.hash(data: Data("fixture".utf8))
    let other = SHA256.hash(data: Data("second".utf8))
    let recent = MetadataEvent(at: now, model: "test", project: "sample", session: key, pair: UsagePair(1, 1))
    var result = MetadataResult(files: 1, events: [key: recent], updated: now)
    var settings = TranscriptSettings(enabled: true, minutes: 5, rates: ["test": ManualRate(input: 1, output: 1)])
    let end = now.addingTimeInterval(1)
    let expiry = result.expires(minutes: settings.minutes)!
    func read(_ at: Date, busy: Bool = false) -> UsageMetadataSummary {
      result.summary(provider: "fixture", settings: settings, busy: busy, from: now, to: end, at: at)
    }
    let fresh = read(expiry.addingTimeInterval(-1))
    precondition(!fresh.partial && fresh.events == 1 && fresh.tokens == 2 && fresh.priced == 1)
    precondition(fresh.estimate == 0.000002)
    let stale = read(expiry)
    precondition(stale.status == "Scan stale")
    let busy = read(now, busy: true)
    settings.enabled = false
    let paused = read(now)
    for hidden in [stale, busy, paused] {
      precondition(hidden.partial && hidden.events == 0 && hidden.sessions == 0)
      precondition(hidden.tokens == 0 && hidden.priced == 0 && hidden.estimate == nil)
    }
    settings.enabled = true
    result.events[other] = MetadataEvent(at: now.addingTimeInterval(-86400), model: nil,
                                         project: nil, session: nil, pair: nil)
    result.finishCoverage()
    precondition(result.partial && !read(now).partial)
    result.skipped = 1
    precondition(read(now).partial)
    result.skipped = 0
    result.events[other] = MetadataEvent(at: now, model: "unpriced", project: "sample",
                                         session: nil, pair: UsagePair(0, 0))
    result.finishCoverage()
    let missing = read(now)
    precondition(result.partial && missing.partial && missing.unidentifiedEvents == 1 && missing.incomplete == 0)
    let panel = SessionTotals(result, rates: settings.rates, from: now, to: end)
    precondition(panel.partial && panel.byProject["sample"]?.pricingCoverage == "1/2 priced")
    precondition(panel.byModel["test"]?.displayedEstimate == "<$0.01")
    precondition(panel.byModel["unpriced"]?.displayedEstimate == "—")
    settings.rates["test"] = ManualRate(input: 0, output: 0)
    let zero = SessionTotals(result, rates: settings.rates, from: now, to: end).all
    precondition(zero.displayedEstimate != "—" && zero.displayedEstimate != "<$0.01")
    precondition(read(now).estimate == 0)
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
    precondition(brief.unidentifiedEvents == 1 && brief.sessions.isEmpty)
    coverageChecks(now)
    result.updated = now
    precondition(result.scanStatus(at: now, minutes: 5, busy: true) == "Scanning")
    let expiry = result.expires(minutes: 5)!
    precondition(result.scanStatus(at: now.addingTimeInterval(-1), minutes: 5, busy: false) == "Scan stale")
    precondition(result.scanStatus(at: expiry.addingTimeInterval(-1), minutes: 5, busy: false) == nil)
    precondition(result.scanStatus(at: expiry, minutes: 5, busy: false) == "Scan stale")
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
    func checkpoint(_ n: Int) -> String { event.replacingOccurrences(of: "50000000", with: String(n)) }
    // The first response is carried on a large seed. Neither an impossible
    // delta nor its repeated copy is billable. A regression cannot lower prior.
    for n in [50_000_010, 50_000_010, 49_999_990, 50_000_115, 50_000_115] {
      codex.add(Data(checkpoint(n).utf8))
    }
    var checkpoints = MetadataResult()
    checkpoints.merge(codex.file)
    let rate = ["gpt-test": ManualRate(input: 1, output: 2)]
    let usage = SessionTotals(checkpoints, rates: rate, hours: 24, now: now).all
    precondition(checkpoints.partial && checkpoints.conflicts == 2 && usage.incomplete == 2)
    precondition(usage.events == 4 && usage.priced == 2 && usage.input == 202 && usage.output == 8)
    precondition(abs(usage.estimate - 218e-6) < 1e-10)
    var delayed = TranscriptParser(.codex, now: now)
    for line in [session, context, event,
                 checkpoint(50_000_010).replacingOccurrences(of: "last_token_usage", with: "missing"),
                 checkpoint(50_000_010),
                 checkpoint(50_000_115).replacingOccurrences(of: "last_token_usage", with: "missing"),
                 checkpoint(50_000_115)] {
      delayed.add(Data(line.utf8))
    }
    precondition(delayed.file.uncertain == 1 && delayed.file.events.values.compactMap(\.pair).count == 2)
    var retry = TranscriptParser(.codex, now: now)
    let future = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
    for item in [session, context, event.replacingOccurrences(of: at, with: future), event] {
      retry.add(Data(item.utf8))
    }
    precondition(retry.file.malformed == 2 && retry.file.events.isEmpty)
    for item in [session, context, "{", context, event] { retry.add(Data(item.utf8)) }
    precondition(retry.file.events.isEmpty)
    for item in [session, context, event] { retry.add(Data(item.utf8)) }
    precondition(retry.file.events.count == 1)
    let split = #""cache_creation":{"ephemeral_5m_input_tokens":5,"ephemeral_1h_input_tokens":3}"#
    for (extra, expected) in [(split, Int64?(20)), (split + #","cache_creation_input_tokens":8"#, 20),
                              (split + #","cache_creation_input_tokens":9"#, nil)] {
      var parser = TranscriptParser(.claude, now: now)
      parser.add(Data(message.replacingOccurrences(of: "2}", with: "2," + extra + "}").utf8))
      precondition(parser.file.events.count == 1 && parser.file.events.first?.value.pair?.input == expected)
    }
    let mismatch = message.replacingOccurrences(of: "2}", with: "2," + split + #","cache_creation_input_tokens":9}"#)
    for copies in [[message, mismatch, message], [mismatch, message]] {
      var parser = TranscriptParser(.claude, now: now)
      for line in copies { parser.add(Data(line.utf8)) }
      parser.add(Data(message.replacingOccurrences(of: "private-source-id", with: "next").utf8))
      var merged = MetadataResult()
      merged.merge(parser.file)
      let billed = SessionTotals(merged, rates: rates, hours: 24, now: now).all
      precondition(merged.conflicts == 1 && billed.priced == 1 && billed.incomplete == 1 && billed.input == 12)
    }
    var conflict = TranscriptParser(.claude, now: now)
    for item in [message, message.replacingOccurrences(of: "10,", with: "11,"), message] {
      conflict.add(Data(item.utf8))
    }
    precondition(conflict.file.uncertain == 1 && conflict.file.events.first?.value.conflicted == true)
    precondition(conflict.file.events.first?.value.pair == nil)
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
    let canonical = folder.resolvingSymlinksInPath()
    let fixture = TranscriptSettings(path: canonical.path, identity: TranscriptEngine.identity(canonical)!, enabled: true)
    try JSONEncoder().encode(fixture).write(to: file, options: .atomic)
    let sessionSource = SessionSource(.claude, profile: folder)
    precondition(sessionSource.settings.identity == fixture.identity)
    sessionSource.refresh()
    precondition(sessionSource.busy)
    let busyState = sessionSource.summary(from: .distantPast, to: Date())
    precondition(busyState.status == "Scanning" && busyState.partial && busyState.estimate == nil)
    sessionSource.pause(forget: true)
    let paused = sessionSource.summary(from: .distantPast, to: Date())
    precondition(paused.status == "Paused" && paused.partial && paused.events == 0 && paused.estimate == nil)
    sessionSource.tick()
    precondition(!sessionSource.busy && sessionSource.result.events.isEmpty && sessionSource.settings.path == nil)
    try JSONEncoder().encode(fixture).write(to: file, options: .atomic)
    let saving = SessionSource(.claude, profile: folder)
    let previous = folder.appendingPathComponent("previous")
    try fs.moveItem(at: file, to: previous)
    try fs.createDirectory(at: file, withIntermediateDirectories: false)
    saving.pause(forget: true)
    precondition(!saving.settings.enabled && saving.unsavedStop && saving.settings.path == nil)
    try fs.removeItem(at: file)
    try fs.moveItem(at: previous, to: file)
    saving.retryStop()
    let recovered = SessionSource(.claude, profile: folder)
    precondition(!saving.unsavedStop && !saving.busy && !recovered.settings.enabled && recovered.settings.path == nil)
    let unpinned = TranscriptSettings(path: canonical.path, enabled: true, rates: rates)
    try JSONEncoder().encode(unpinned).write(to: file, options: .atomic)
    let migrated = SessionSource(.claude, profile: folder)
    precondition(!migrated.settings.enabled && migrated.settings.path == nil && migrated.settings.rates == rates)
    precondition(!migrated.warning.isEmpty)
    try Data(repeating: 32, count: 65537).write(to: file)
    let tooLarge = SessionSource(.claude, profile: folder)
    precondition(!tooLarge.settings.enabled && !tooLarge.warning.isEmpty)
    print("Local session metadata passed ID deduplication, redaction, explicit cache counts, inherited totals, pricing, profile and window checks.")
  }
  #endif
}

extension UsageMetadata {
  @MainActor static func retryPendingOptOut() -> Bool {
    for source in sources { source.retryStop() }
    return sources.contains { $0.unsavedStop }
  }
}
