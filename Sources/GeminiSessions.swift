import AppKit
import CryptoKit
import Darwin
import SwiftUI

private enum GeminiLogError: Error { case invalid, limit, unavailable }

private let geminiDeadline = CodingUserInfoKey(rawValue: "geminiScanDeadline")!

private func checkGeminiScan(_ deadline: ContinuousClock.Instant) throws {
  try Task.checkCancellation()
  guard ContinuousClock.now < deadline else { throw GeminiLogError.limit }
}

// Decode metadata only. Chat content, prompts and tool results have no fields.
private struct GeminiCounts: Decodable {
  var input, output, cached, thoughts, total: Int64?

  mutating func merge(_ other: Self) throws {
    func field(_ old: Int64?, _ new: Int64?) throws -> Int64? {
      guard let new else { return old }
      guard (0...1_000_000_000).contains(new), old == nil || old == new else {
        throw GeminiLogError.invalid
      }
      return new
    }
    input = try field(input, other.input)
    output = try field(output, other.output)
    cached = try field(cached, other.cached)
    thoughts = try field(thoughts, other.thoughts)
    total = try field(total, other.total)
  }

  var tokens: Int64? {
    guard let input, let output, (cached ?? 0) <= input,
          let total, total >= input + output + (thoughts ?? 0) else { return nil }
    return total
  }
}

private struct GeminiMessage: Decodable {
  let type, id, timestamp, model: String?
  let tokens: GeminiCounts?
}

private struct GeminiEnvelope: Decodable {
  let sessionId: String?
  let messages: [GeminiMessage]?
  enum CodingKeys: String, CodingKey { case sessionId, messages }
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    sessionId = try fields.decodeIfPresent(String.self, forKey: .sessionId)
    guard fields.contains(.messages) else { messages = nil; return }
    var rows = try fields.nestedUnkeyedContainer(forKey: .messages)
    guard let deadline = decoder.userInfo[geminiDeadline] as? ContinuousClock.Instant else {
      throw GeminiLogError.invalid
    }
    var decoded = [GeminiMessage]()
    while !rows.isAtEnd {
      if decoded.count.isMultiple(of: 64) { try checkGeminiScan(deadline) }
      guard decoded.count < 20_000 else { throw GeminiLogError.limit }
      decoded.append(try rows.decode(GeminiMessage.self))
    }
    messages = decoded
  }
}

private struct GeminiRecord: Decodable {
  enum CodingKeys: String, CodingKey { case patch = "$set" }
  let header: GeminiEnvelope
  let patch: GeminiEnvelope?
  let single: GeminiMessage?
  init(from decoder: Decoder) throws {
    header = try GeminiEnvelope(from: decoder)
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    patch = try fields.decodeIfPresent(GeminiEnvelope.self, forKey: .patch)
    guard header.messages == nil || patch?.messages == nil else { throw GeminiLogError.invalid }
    single = header.messages == nil && patch?.messages == nil ? try GeminiMessage(from: decoder) : nil
  }
}

private struct GeminiReply {
  var at: Date?
  var model: String?
  var counts = GeminiCounts()
  var conflict = false

  mutating func merge(at date: Date?, model name: String?, counts values: GeminiCounts?) {
    if let date, let at, date != at { conflict = true }
    if let name, let model, name != model { conflict = true }
    at = at ?? date
    model = model ?? name
    if let values {
      do { try counts.merge(values) } catch { conflict = true }
    }
  }
}

private struct GeminiIndex: Sendable {
  struct Event: Sendable {
    let at: Date
    let model: String?
    let tokens: Int64?
  }
  var events = [Event]()
  var files = 0
  var skipped = 0
  let checked: Date
  var expires: Date { checked.addingTimeInterval(1020) }
  func isCurrent(at now: Date) -> Bool { checked <= now && now < expires }

  func summary(from: Date, to: Date) -> String {
    var count = 0, incomplete = 0, total: Int64 = 0
    for event in events where from <= event.at && event.at < to {
      count += 1
      if let tokens = event.tokens { total += tokens } else { incomplete += 1 }
    }
    var text = count == 0 ? "No matching responses" : (count == 1 ? "1 response" : "\(count) responses")
    if count > incomplete { text += " · \(total.formatted()) reported tokens" }
    if incomplete > 0 { text += " · \(incomplete) missing counts" }
    if skipped > 0 { text += " · Partial" }
    return text
  }
}

private struct GeminiParser {
  private typealias ID = SHA256.Digest
  private struct Key: Hashable { let session, message: ID }
  private var replies = [Key: GeminiReply]()
  private let decoder = JSONDecoder()
  private let simple = ISO8601DateFormatter()
  private let precise: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  var index: GeminiIndex
  init(now: Date) { index = GeminiIndex(checked: now) }

  private func identifier(_ id: String) throws -> ID {
    guard (1...256).contains(id.utf8.count), id.utf8.allSatisfy({ (33...126).contains($0) }) else {
      throw GeminiLogError.invalid
    }
    return SHA256.hash(data: Data(id.utf8))
  }

  mutating func ingest(_ data: Data, lines: Bool, deadline: ContinuousClock.Instant) throws {
    var session: ID?
    var local = [ID: GeminiReply]()
    decoder.userInfo[geminiDeadline] = deadline
    var records = 0
    var recognized = false
    func consume(_ bytes: Data) throws {
      try Task.checkCancellation()
      records += 1
      guard records <= 20_000, ContinuousClock.now < deadline else { throw GeminiLogError.limit }
      let record = try decoder.decode(GeminiRecord.self, from: bytes)
      for name in [record.header.sessionId, record.patch?.sessionId].compactMap({ $0 }) {
        let id = try identifier(name)
        guard session == nil || session == id else { throw GeminiLogError.invalid }
        session = id
      }
      try checkGeminiScan(deadline)
      // A JSONL header can precede messages. Metadata alone cannot
      // establish zero activity, while an explicit empty array can.
      let messages = record.patch?.messages ?? record.header.messages
      if messages?.isEmpty == true { recognized = true }
      let items = messages ?? record.single.map { [$0] } ?? []
      for (offset, item) in items.enumerated() {
        if offset.isMultiple(of: 64) { try checkGeminiScan(deadline) }
        if item.type == "gemini" || item.type == "user" { recognized = true }
        guard item.type == "gemini" || item.type == nil else { continue }
        guard let raw = item.id else {
          if item.type == "gemini" { index.skipped += 1 }
          continue
        }
        let id = try identifier(raw)
        guard item.type == "gemini" || local[id] != nil else { continue }
        var reply = local[id] ?? GeminiReply()
        var date: Date?
        if let stamp = item.timestamp {
          guard (20...64).contains(stamp.utf8.count),
                let time = precise.date(from: stamp) ?? simple.date(from: stamp),
                time <= index.checked else { throw GeminiLogError.invalid }
          date = time
        }
        let model = item.model.flatMap { name in
          name.utf8.count <= 80 && name.range(of: #"^gemini-[a-z0-9][a-z0-9._-]*$"#,
            options: .regularExpression) != nil ? name : nil
        }
        reply.merge(at: date, model: model, counts: item.tokens)
        local[id] = reply
        guard local.count <= 20_000 else { throw GeminiLogError.limit }
      }
    }
    if lines {
      var start = data.startIndex
      while start < data.endIndex, let end = data[start...].firstIndex(of: 10) {
        if end > start { try consume(data[start..<end]) }
        start = end + 1
      }
      guard start == data.endIndex else { throw GeminiLogError.invalid }
    } else { try consume(data) }
    try checkGeminiScan(deadline)
    guard let session, recognized else { throw GeminiLogError.invalid }
    for (offset, pair) in local.enumerated() {
      if offset.isMultiple(of: 64) { try checkGeminiScan(deadline) }
      let (id, value) = pair
      let key = Key(session: session, message: id)
      guard replies[key] != nil || replies.count < 20_000 else { throw GeminiLogError.limit }
      var reply = replies[key] ?? GeminiReply()
      reply.merge(at: value.at, model: value.model, counts: value.counts)
      reply.conflict = reply.conflict || value.conflict
      replies[key] = reply
    }
    try checkGeminiScan(deadline)
    index.files += 1
  }

  func finish(deadline: ContinuousClock.Instant) throws -> GeminiIndex {
    var result = index
    for (offset, reply) in replies.values.enumerated() {
      if offset.isMultiple(of: 64) { try checkGeminiScan(deadline) }
      guard !reply.conflict, let date = reply.at else { result.skipped += 1; continue }
      guard index.checked.timeIntervalSince(date) <= 30 * 86400 else { continue }
      result.events.append(.init(at: date, model: reply.model, tokens: reply.counts.tokens))
    }
    try checkGeminiScan(deadline)
    return result
  }
}

// The user selects the CLI tmp directory itself. Walk descriptor-relative
// project/chats entries, never the parent Gemini directory or its settings.
private struct GeminiLocation: Codable, Sendable {
  let path: String
  let device: dev_t
  let inode: ino_t
  var enabled = false
  static let flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC

  private static func directory(_ path: String, parent: Int32 = AT_FDCWD) throws -> (Int32, stat) {
    if parent == AT_FDCWD {
      guard path.hasPrefix("/"), path != "/", !path.utf8.contains(0), path.utf8.count <= 4096,
            path != FileManager.default.homeDirectoryForCurrentUser.path,
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
        throw GeminiLogError.unavailable
      }
    }
    let fd = openat(parent, path, flags | O_DIRECTORY)
    var info = stat(), volume = statfs()
    guard fd >= 0 else { throw GeminiLogError.unavailable }
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
          info.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(fd, &volume) == 0,
          volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
      close(fd)
      throw GeminiLogError.unavailable
    }
    return (fd, info)
  }

  init(_ url: URL) throws {
    guard url.isFileURL else { throw GeminiLogError.unavailable }
    let (fd, info) = try Self.directory(url.path)
    close(fd)
    path = url.path
    device = info.st_dev
    inode = info.st_ino
  }

  static func read(_ fd: Int32, limit: Int, privateFile: Bool = false) throws -> Data {
    guard fd >= 0 else { throw GeminiLogError.invalid }
    defer { close(fd) }
    var s = stat(), end = stat()
    guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_uid == geteuid(),
          s.st_nlink == 1, s.st_mode & (privateFile ? 0o077 : 0o022) == 0,
          s.st_flags & UInt32(SF_DATALESS) == 0, s.st_size > 0, s.st_size <= limit,
          let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(s.st_size)),
          data.count == s.st_size, fstat(fd, &end) == 0, end.st_size == s.st_size,
          end.st_ctimespec.tv_sec == s.st_ctimespec.tv_sec, end.st_ctimespec.tv_nsec == s.st_ctimespec.tv_nsec
    else { throw GeminiLogError.invalid }
    return data
  }

  func scan(now: Date) throws -> GeminiIndex {
    try Task.checkCancellation()
    guard enabled else { throw GeminiLogError.unavailable }
    let deadline = ContinuousClock.now + .seconds(8)
    var entries = 0, files = 0, left = 64 * 1024 * 1024
    var parser = GeminiParser(now: now)
    func names(_ fd: Int32) throws -> [String] {
      let copy = dup(fd)
      guard copy >= 0 else { throw GeminiLogError.unavailable }
      guard let stream = fdopendir(copy) else { close(copy); throw GeminiLogError.unavailable }
      defer { closedir(stream) }
      var result = [String]()
      while true {
        try Task.checkCancellation()
        guard entries < 16_384, ContinuousClock.now < deadline else { throw GeminiLogError.limit }
        errno = 0
        guard let row = readdir(stream) else {
          guard errno == 0 else { throw GeminiLogError.unavailable }
          break
        }
        entries += 1
        let length = Int(row.pointee.d_namlen)
        if let name = withUnsafeBytes(of: row.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) }),
           !name.hasPrefix(".") { result.append(name) }
      }
      return result
    }
    let (root, info) = try Self.directory(path)
    defer { close(root) }
    guard info.st_dev == device, info.st_ino == inode else { throw GeminiLogError.unavailable }
    for project in try names(root) {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw GeminiLogError.limit }
      var entry = stat()
      guard fstatat(root, project, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { parser.index.skipped += 1; continue }
      guard entry.st_mode & S_IFMT == S_IFDIR else { continue }
      guard let (folder, dirInfo) = try? Self.directory(project, parent: root) else { parser.index.skipped += 1; continue }
      defer { close(folder) }
      guard dirInfo.st_dev == device else { parser.index.skipped += 1; continue }
      if fstatat(folder, "chats", &entry, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { continue }
      guard let (chats, chatInfo) = try? Self.directory("chats", parent: folder) else { parser.index.skipped += 1; continue }
      defer { close(chats) }
      guard chatInfo.st_dev == device else { parser.index.skipped += 1; continue }
      for name in try names(chats) where name.hasPrefix("session-") && (name.hasSuffix(".json") || name.hasSuffix(".jsonl")) {
        try Task.checkCancellation()
        files += 1
        guard files <= 1024, ContinuousClock.now < deadline else { throw GeminiLogError.limit }
        guard fstatat(chats, name, &entry, AT_SYMLINK_NOFOLLOW) == 0, entry.st_mode & S_IFMT == S_IFREG,
              entry.st_flags & UInt32(SF_DATALESS) == 0, entry.st_size > 0, entry.st_size <= 8 * 1024 * 1024
        else { parser.index.skipped += 1; continue }
        let size = Int(entry.st_size)
        guard size <= left else { throw GeminiLogError.limit }
        left -= size
        do {
          try checkGeminiScan(deadline)
          let data = try Self.read(openat(chats, name, Self.flags), limit: size)
          try parser.ingest(data, lines: name.hasSuffix(".jsonl"), deadline: deadline)
        } catch GeminiLogError.limit { throw GeminiLogError.limit }
          catch is CancellationError { throw CancellationError() }
          catch { parser.index.skipped += 1 }
      }
    }
    try Task.checkCancellation()
    let (current, final) = try Self.directory(path)
    close(current)
    guard final.st_dev == device, final.st_ino == inode else { throw GeminiLogError.unavailable }
    return try parser.finish(deadline: deadline)
  }
}

@MainActor private final class GeminiSessionModel: ObservableObject {
  @Published private(set) var location: GeminiLocation?
  @Published private(set) var index: GeminiIndex?
  @Published private(set) var busy = false
  @Published private(set) var warning = ""
  @Published private(set) var retry = false
  private let file: URL
  private var worker: Task<GeminiIndex, Error>?
  private var revision = 0
  private var scheduleID = 0
  private var timer: Timer?

  init(profile: URL) {
    file = profile.appendingPathComponent("gemini-sessions.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    do {
      let data = try GeminiLocation.read(fd, limit: 16384, privateFile: true)
      location = try JSONDecoder().decode(GeminiLocation.self, from: data)
    } catch { warning = "Unreadable settings. Choose the folder again." }
  }

  func choose() {
    let picker = NSOpenPanel()
    picker.canChooseDirectories = true
    picker.canChooseFiles = false
    picker.resolvesAliases = false
    let suggested = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".gemini/tmp", isDirectory: true)
    if (try? GeminiLocation(suggested)) != nil { picker.directoryURL = suggested }
    picker.message = "Choose the Gemini CLI tmp folder. Enable collection separately."
    picker.prompt = "Select folder"
    guard picker.runModal() == .OK, let url = picker.url else { return }
    do { save(try GeminiLocation(url)) }
    catch { warning = "Choose a local folder you own without links or shared write access." }
  }

  private func replaceSelection(_ next: GeminiLocation?) {
    scheduleID += 1
    revision += 1
    worker?.cancel()
    worker = nil
    timer?.invalidate()
    timer = nil
    busy = false
    index = nil
    location = next
    changed()
  }

  func save(_ next: GeminiLocation?) {
    // Pause and Forget revoke the in-memory grant before disk I/O.
    let stopping = next == nil || (next?.enabled == false && next?.path == location?.path)
    if stopping { replaceSelection(next) }
    do {
      if let next { try JSONEncoder().encode(next).write(to: file, options: .atomic) }
      else if unlink(file.path) != 0 && errno != ENOENT { throw GeminiLogError.unavailable }
      warning = ""
      retry = false
    } catch {
      guard stopping else {
        warning = "Couldn’t save changes. Previous settings still apply."
        return
      }
      retry = true
      warning = "Stopped for this session. Retry saving before quitting."
    }
    if !stopping { replaceSelection(next) }
    start()
  }

  @discardableResult
  func retryPendingOptOut() -> Bool {
    guard retry, location?.enabled != true else { return retry }
    save(location)
    return retry
  }

  func health(at now: Date) -> String {
    if retry { return "Stopped · retry saving settings" }
    if busy { return "Scanning" }
    if !warning.isEmpty { return "Check folder or settings" }
    guard let location else { return "Off" }
    guard location.enabled else { return "Paused" }
    guard let index else { return "Waiting for scan" }
    guard index.isCurrent(at: now) else { return "Scan stale" }
    if index.skipped > 0 || index.events.contains(where: { $0.tokens == nil }) { return "Partial scan" }
    return index.events.isEmpty ? "No matching responses" : "Scan complete"
  }

  func start() {
    #if !OPS_TEST
    guard timer == nil, location?.enabled == true else { return }
    refresh()
    let ticket = scheduleID
    let wake = Timer(timeInterval: 900, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.scheduleID == ticket else { return }
        self.refresh()
      }
    }
    wake.tolerance = 10
    RunLoop.main.add(wake, forMode: .common)
    timer = wake
    #endif
  }

  private func changed() {
    NotificationCenter.default.post(name: Notification.Name("opsLocalSessionsChanged"), object: nil)
  }

  func refresh() {
    guard let location, location.enabled, !busy else { return }
    busy = true
    revision += 1
    let ticket = revision
    let work = Task.detached(priority: .utility) { try location.scan(now: Date()) }
    worker = work
    Task { [weak self] in
      let result = await work.result
      self?.finish(result, ticket: ticket)
    }
    changed()
  }

  fileprivate func finish(_ result: Result<GeminiIndex, Error>, ticket: Int) {
    guard busy, revision == ticket, location?.enabled == true else { return }
    worker = nil
    busy = false
    index = nil
    switch result {
    case .success(let value):
      index = value
      warning = value.files == 0 ? "No readable session files. Check your folder choice." : ""
    case .failure(GeminiLogError.limit):
      warning = "Scan limit reached. Choose a smaller archive."
    case .failure:
      warning = "Folder unavailable or replaced. Choose it again."
    }
    changed()
  }

  #if OPS_TEST
  var currentTicket: Int { revision }
  #endif

  func summary(from: Date, to: Date) -> String? {
    guard from < to, location?.enabled == true else { return nil }
    let prefix = "Gemini CLI · "
    if busy { return prefix + "Scanning" }
    guard let index, index.files > 0 else { return prefix + "No readable sessions" }
    guard index.isCurrent(at: Date()) else { return prefix + "Scan stale" }
    return prefix + index.summary(from: from, to: to)
  }
}

private struct GeminiSessionPanel: View {
  @ObservedObject var model: GeminiSessionModel
  @State private var days = 1
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Gemini CLI sessions").font(.largeTitle.bold())
      Text("Choose ~/.gemini/tmp, then turn on collection. Use ⇧⌘G to enter the path if needed. Reads session-*.json and .jsonl in each project’s chats folder every 15 minutes while open. No sign-in or network access.")
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Choose folder…") { model.choose() }
        Text(verbatim: model.location?.path ?? "No folder selected").privacySensitive().lineLimit(1).truncationMode(.middle)
      }
      if let selection = model.location {
        HStack {
          Toggle("Collect while open", isOn: Binding(get: { selection.enabled }, set: { active in
            var next = selection
            next.enabled = active
            model.save(next)
          }))
          Spacer()
          if model.busy { ProgressView().controlSize(.small) }
          Button("Read now") { model.refresh() }.disabled(!selection.enabled || model.busy)
          Button("Forget folder", role: .destructive) { model.save(nil) }
        }
      }
      if !model.warning.isEmpty { Text(model.warning).foregroundStyle(.orange) }
      if model.retry { Button("Retry saving off") { _ = model.retryPendingOptOut() } }
      if let index = model.index {
        TimelineView(.explicit([Date.distantPast, index.checked, index.expires])) { tick in
          let end = max(tick.date, Date())
          if index.isCurrent(at: end) {
            results(index, through: end)
          } else {
            Text("Scan stale. Read again to see current counts.").foregroundStyle(.orange)
            Spacer()
          }
        }
      } else { Spacer() }
      Text("Only the folder, its identity and collection choice are saved. Pausing clears in-memory counts. Totals require reported input, output and total tokens. Cached tokens are never added twice.")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(20)
  }

  @ViewBuilder private func results(_ index: GeminiIndex, through end: Date) -> some View {
    let start = end.addingTimeInterval(-Double(days * 86400))
    let groups = Dictionary(grouping: index.events.filter { start <= $0.at && $0.at < end }) { $0.model ?? "Unknown model" }
    Picker("Period", selection: $days) {
      Text("24 hours").tag(1)
      Text("7 days").tag(7)
      Text("30 days").tag(30)
    }.pickerStyle(.segmented)
    Text(index.summary(from: start, to: end)).font(.headline)
    Text("Read \(index.checked.formatted()) · \(index.files) files · \(index.skipped) skipped files or records")
      .foregroundStyle(.secondary)
    List(groups.keys.sorted(), id: \.self) { name in
      let events = groups[name] ?? []
      let tokens = events.compactMap(\.tokens)
      HStack {
        Text(verbatim: name).privacySensitive().lineLimit(1)
        Spacer()
        Text("\(events.count) responses")
        Text(tokens.isEmpty ? "—" : "\(tokens.reduce(0,+).formatted()) tokens")
      }
    }
  }
}

@MainActor enum GeminiSessions {
  private static var source: GeminiSessionModel?
  private static var window: NSWindow?

  static func start() {
    guard source == nil else { return }
    source = GeminiSessionModel(profile: liveState)
    source?.start()
  }

  static func retryPendingOptOut() -> Bool {
    source?.retryPendingOptOut() ?? false
  }

  static func healthSummary() -> String {
    source?.health(at: Date()) ?? "Not started"
  }

  static func summary(from: Date, to: Date) -> String? {
    source?.summary(from: from, to: to)
  }

  static func show() {
    start()
    guard let source else { return }
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 530),
        styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "Gemini CLI sessions · \($0)" } ?? "Gemini CLI sessions · Ops Local"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      let host = NSHostingView(rootView: GeminiSessionPanel(model: source))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 560, height: 460)
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  #if OPS_TEST
  static func test() {
    do { try fixtures() } catch { fatalError("Gemini CLI session fixture failed: \(error)") }
  }

  private static func fixtures() throws {
    let fs = FileManager.default
    guard let path = realpath(fs.temporaryDirectory.path, nil) else { preconditionFailure() }
    defer { free(path) }
    let profile = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
    let root = profile.appendingPathComponent("tmp")
    let chats = root.appendingPathComponent("project/chats")
    try fs.createDirectory(at: chats, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: profile) }
    let now = Date()
    let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-1))
    let reply = #"{"type":"gemini","id":"private-response","timestamp":"\#(stamp)","model":"gemini-fixture","content":"private-text"}"#
    let document = #"{"sessionId":"private-session","messages":[{"type":"user","content":"private-text"},\#(reply)]}"#
    let patch = #"{"$set":{"messages":[{"id":"private-response","tokens":{"input":11,"output":5,"cached":3,"thoughts":4,"total":20}}]}}"#
    let limit = ContinuousClock.now + .seconds(8)
    for unsupported in [
      #"{"sessionId":"fixture","responses":[]}"#,
      #"{"sessionId":"fixture","type":"session","responses":[]}"#,
      #"{"sessionId":"fixture","messages":[{}]}"#,
      #"{"sessionId":"fixture","messages":[\#(reply)],"$set":{"messages":[]}}"#
    ] {
      var parser = GeminiParser(now: now)
      do {
        try parser.ingest(Data(unsupported.utf8), lines: false, deadline: limit)
        preconditionFailure("Unsupported session counted as empty")
      } catch GeminiLogError.invalid {}
      precondition(parser.index.files == 0)
    }
    var empty = GeminiParser(now: now)
    try empty.ingest(Data(#"{"sessionId":"fixture","messages":[]}"#.utf8), lines: false, deadline: limit)
    let validEmpty = try empty.finish(deadline: limit)
    precondition(validEmpty.files == 1 && validEmpty.events.isEmpty && validEmpty.skipped == 0)
    for data in [nil, Data(document.utf8)] {
      var parser = GeminiParser(now: now)
      if let data { try parser.ingest(data, lines: false, deadline: limit) }
      do {
        _ = try parser.finish(deadline: .now)
        preconditionFailure("Expired scan published")
      } catch GeminiLogError.limit {}
    }
    let first = chats.appendingPathComponent("session-one.json")
    let second = chats.appendingPathComponent("session-two.jsonl")
    try Data(document.utf8).write(to: first)
    try Data((document + "\n" + patch + "\n").utf8).write(to: second)
    try Data(document.utf8).write(to: chats.appendingPathComponent("credentials.json"))
    try Data(document.utf8).write(to: root.appendingPathComponent("session-wrong.json"))
    var location = try GeminiLocation(root)
    precondition((try? location.scan(now: now)) == nil)
    location.enabled = true
    let report = try location.scan(now: now)
    precondition(report.files == 2 && report.events.count == 1 && report.skipped == 0)
    precondition(report.events.first?.tokens == 20 && report.events.first?.model == "gemini-fixture")
    precondition(!String(describing: report).contains("private-"))
    let header = #"{"$set":{"sessionId":"private-session"}}"#
    let single = #"{"id":"private-response","tokens":{"input":11,"cached":3,"output":5,"thoughts":4,"total":20}}"#
    try Data(([header, reply, single, ""].joined(separator: "\n")).utf8).write(to: second)
    let appended = try location.scan(now: now)
    precondition(appended.events.count == 1 && appended.events.first?.tokens == 20 && appended.skipped == 0)
    precondition(report.summary(from: now, to: .distantFuture) == "No matching responses")
    try fs.createSymbolicLink(at: chats.appendingPathComponent("session-link.json"), withDestinationURL: first)
    try Data((document + "\n" + patch).utf8).write(to: second)
    let torn = try location.scan(now: now)
    precondition(torn.skipped == 2 && torn.events.count == 1 && torn.events.first?.tokens == nil)
    let conflict = patch.replacingOccurrences(of: "20", with: "21")
    try Data(([document, patch, conflict, patch, ""].joined(separator: "\n")).utf8).write(to: second)
    let ambiguous = try location.scan(now: now)
    precondition(ambiguous.events.isEmpty && ambiguous.skipped == 2)
    try Data((document + "\n" + #"{"sessionId":"different"}"# + "\n").utf8).write(to: second)
    let changed = try location.scan(now: now)
    precondition(changed.skipped == 2 && changed.files == 1)
    let handle = try FileHandle(forWritingTo: second)
    try handle.truncate(atOffset: 8 * 1024 * 1024 + 1)
    try handle.close()
    let oversized = try location.scan(now: now)
    precondition(oversized.skipped == 2 && oversized.files == 1)
    let model = GeminiSessionModel(profile: profile)
    let prior = source
    defer { source = prior }
    source = model
    precondition(healthSummary() == "Off" && !retryPendingOptOut())
    precondition(model.location == nil && model.summary(from: .distantPast, to: now) == nil)
    model.save(location)
    precondition(GeminiSessionModel(profile: profile).location?.enabled == true)
    model.refresh()
    precondition(healthSummary() == "Scanning")
    model.finish(.success(report), ticket: model.currentTicket)
    precondition(model.health(at: now) == "Scan complete")
    precondition(!report.isCurrent(at: now.addingTimeInterval(-1)))
    precondition(report.isCurrent(at: report.expires.addingTimeInterval(-1)))
    precondition(!report.isCurrent(at: report.expires))
    precondition(model.health(at: report.expires) == "Scan stale")
    model.refresh()
    let ticket = model.currentTicket
    let changedSignal = DispatchSemaphore(value: 0)
    let observer = NotificationCenter.default.addObserver(forName: Notification.Name("opsLocalSessionsChanged"),
      object: nil, queue: nil) { _ in
        MainActor.assumeIsolated {
          // Observers see revocation before the old grant leaves disk.
          if !model.busy && model.index == nil && model.currentTicket != ticket,
             GeminiSessionModel(profile: profile).location?.enabled == true {
            changedSignal.signal()
          }
        }
      }
    location.enabled = false
    model.save(location)
    NotificationCenter.default.removeObserver(observer)
    precondition(changedSignal.wait(timeout: .now()) == .success && healthSummary() == "Paused")
    model.finish(.success(report), ticket: ticket)
    precondition(!model.busy && model.index == nil && model.summary(from: .distantPast, to: now) == nil)
    let config = profile.appendingPathComponent("gemini-sessions.json")
    let saved = try String(contentsOf: config, encoding: .utf8)
    precondition(!saved.contains("private-") && !saved.contains("gemini-fixture"))
    location.enabled = true
    model.save(location)
    model.refresh()
    model.finish(.success(report), ticket: ticket)
    precondition(model.busy && model.index == nil)
    let backup = profile.appendingPathComponent("active")
    try fs.moveItem(at: config, to: backup)
    try fs.createDirectory(at: config, withIntermediateDirectories: false)
    location.enabled = false
    model.save(location)
    precondition(retryPendingOptOut() && healthSummary().contains("retry") && !model.busy && model.index == nil)
    try fs.removeItem(at: config)
    try fs.moveItem(at: backup, to: config)
    precondition(!retryPendingOptOut() && GeminiSessionModel(profile: profile).location?.enabled == false)
    try fs.removeItem(at: config)
    try fs.createDirectory(at: config, withIntermediateDirectories: false)
    model.save(nil)
    precondition(model.retry && model.location == nil && model.index == nil)
    try fs.removeItem(at: config)
    precondition(!retryPendingOptOut() && !model.retry && !fs.fileExists(atPath: config.path))
    try fs.moveItem(at: root, to: profile.appendingPathComponent("moved"))
    try fs.createDirectory(at: root, withIntermediateDirectories: false)
    location.enabled = true
    precondition((try? location.scan(now: now)) == nil)
    print("Gemini CLI sessions passed opt-in, metadata projection, patches, conflicts, incomplete files, links, limits, pause, retry, revocation, diagnostics and replacement checks.")
  }
  #endif
}
