import Darwin
import Foundation

struct CodexWindow: Sendable {
  let label: String
  let usedPercent: Double
  let resetsAt: Date?
  let windowMinutes: Int?
}

struct CodexUsage: Sendable {
  let windows: [CodexWindow]
  let observedAt: Date
  let resetCredits: Int?

  func isCurrent(at now: Date) -> Bool {
    (0..<900).contains(now.timeIntervalSince(observedAt))
  }
}

// The CLI owns authentication. Never surface raw errors, identifiers or notifications.
enum CodexError: LocalizedError, Sendable {
  case missing, launch, closed, timedOut, unsupported, unavailable, noLimits, malformed

  var errorDescription: String? {
    switch self {
    case .missing: return "Install Codex or choose its executable."
    case .launch: return "Couldn’t start Codex. Check the selected executable."
    case .closed: return "Codex closed before returning usage. Check your CLI installation."
    case .timedOut: return "Codex took too long to respond. Try again."
    case .unsupported: return "Update Codex to a version that supports usage limits."
    case .unavailable: return "Couldn’t read limits. Check your Codex sign-in and connection."
    case .noLimits: return "Codex reported no usage limits for this account."
    case .malformed: return "Codex returned an unreadable usage response."
    }
  }
}

enum CodexConnector {
  // Do not run a shell or look in the current working directory. A stale explicit
  // choice must fail instead of silently selecting another installation.
  static func detect(executable: URL? = nil) -> URL? {
    let files = FileManager.default
    let home = files.homeDirectoryForCurrentUser
    let candidates =
      executable.map { [$0] } ?? [
        URL(fileURLWithPath: "/Applications/Codex.app"),
        home.appendingPathComponent("Applications/Codex.app"),
        home.appendingPathComponent(".local/bin/codex"),
        URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
        URL(fileURLWithPath: "/usr/local/bin/codex"),
      ]
    for candidate in candidates where candidate.isFileURL {
      let file =
        candidate.pathExtension.lowercased() == "app"
        ? candidate.appendingPathComponent("Contents/Resources/codex") : candidate
      let resolved = file.resolvingSymlinksInPath()
      if files.isExecutableFile(atPath: resolved.path),
        (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      {
        return file
      }
    }
    return nil
  }

  static func read(
    executable: URL? = nil, explicitSelection: Bool = false,
    permit: QuotaReadPermit? = nil,
    completion: @escaping @MainActor @Sendable (Result<CodexUsage, CodexError>) -> Void
  ) {
    DispatchQueue.global(qos: .utility).async {
      let result: Result<CodexUsage, CodexError>
      do {
        try permit?.check()
        guard let file = detect(executable: executable) else { throw CodexError.missing }
        result = .success(try fetch(file, explicitSelection: explicitSelection, permit: permit))
      } catch {
        result = .failure(error as? CodexError ?? .unavailable)
      }
      DispatchQueue.main.async { completion(result) }
    }
  }

  // Decode only the documented quota fields. A second limit group is identified
  // by position so custom server labels cannot leak private strings into the UI.
  private struct Response: Decodable {
    struct Window: Decodable {
      let usedPercent: Double
      let windowDurationMins: Int?
      let resetsAt: Double?
    }
    struct Group: Decodable { let primary, secondary: Window? }
    struct Credits: Decodable { let availableCount: Int? }
    let rateLimits: Group?
    let rateLimitsByLimitId: [String: Group]?
    let rateLimitResetCredits: Credits?
  }

  static func parse(_ data: Data) throws -> CodexUsage {
    guard let payload = try? JSONDecoder().decode(Response.self, from: data) else {
      throw CodexError.malformed
    }
    let grouped = payload.rateLimitsByLimitId ?? [:]
    let keys = ["codex"] + grouped.keys.filter { $0 != "codex" }.sorted()
    var groups = keys.compactMap { grouped[$0] }
    if !groups.contains(where: { $0.primary != nil || $0.secondary != nil }),
      let fallback = payload.rateLimits
    {
      groups = [fallback]
    }
    var windows: [CodexWindow] = []
    for (index, group) in groups.enumerated() {
      for window in [group.primary, group.secondary].compactMap({ $0 }) {
        guard (0...100).contains(window.usedPercent),
          window.windowDurationMins.map({ $0 > 0 }) ?? true,
          window.resetsAt.map({ (0...253_402_300_799).contains($0) }) ?? true
        else {
          throw CodexError.malformed
        }
        let label: String
        switch window.windowDurationMins {
        case 300: label = "5-hour limit"
        case 10080: label = "Weekly limit"
        case let minutes?: label = "\(minutes)-minute limit"
        case nil: label = "Usage limit"
        }
        let prefix = index == 0 ? "" : "Group \(index+1) · "
        windows.append(
          CodexWindow(
            label: prefix + label, usedPercent: window.usedPercent,
            resetsAt: window.resetsAt.map(Date.init(timeIntervalSince1970:)),
            windowMinutes: window.windowDurationMins))
      }
    }
    guard !windows.isEmpty else { throw CodexError.noLimits }
    let credits = payload.rateLimitResetCredits?.availableCount
    guard (credits ?? 0) >= 0 else { throw CodexError.malformed }
    return CodexUsage(windows: windows, observedAt: Date(), resetCredits: credits)
  }

  static func fetch(_ executable: URL, timeout: TimeInterval = 15, explicitSelection: Bool = false,
                    permit: QuotaReadPermit? = nil)
    throws -> CodexUsage
  {
    let child: QuotaProcess
    do {
      child = try QuotaProcess(
        executable, ["app-server"], timeout: timeout, explicitSelection: explicitSelection,
        permit: permit)
    } catch {
      throw CodexError.launch
    }
    defer { child.stop() }

    func send(_ line: String) throws {
      do { try child.send(line) } catch { throw CodexError.closed }
    }
    try send(
      #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ops_local","version":"1.0.0"}}}"#
    )
    var pending = Data()
    var expected = 1
    while true {
      do {
        guard let chunk = try child.next() else { throw CodexError.closed }
        pending.append(chunk)
      } catch QuotaProcess.Failure.timeout { throw CodexError.timedOut } catch QuotaProcess.Failure
        .tooLarge
      { throw CodexError.malformed } catch { throw CodexError.closed }
      while let end = pending.firstIndex(of: 10) {
        let line = pending.prefix(upTo: end)
        pending.removeSubrange(...end)
        guard let envelope = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
          throw CodexError.malformed
        }
        guard envelope["id"] as? Int == expected, envelope["method"] == nil else { continue }
        if let error = envelope["error"] as? [String: Any] {
          throw error["code"] as? Int == -32601 ? CodexError.unsupported : CodexError.unavailable
        }
        guard let result = envelope["result"] as? [String: Any] else { throw CodexError.malformed }
        if expected == 2 {
          return try parse(JSONSerialization.data(withJSONObject: result))
        }
        expected = 2
        try send(#"{"method":"initialized","params":{}}"#)
        try send(#"{"id":2,"method":"account/rateLimits/read","params":{}}"#)
      }
    }
  }
}

struct ApprovedTool: Codable, Equatable, Sendable {
  let command: String
  let canonical: String
  let explicitSelection: Bool
  // Legacy schedules lack this field. Require a fresh approval instead of
  // assigning the old path to whatever executable now occupies it.
  var identity: Identity?
  var launch: Launch?
  enum Launch: Codable, Equatable, Sendable {
    case direct
    case node(path: String, canonical: String, identity: Identity)
  }
  var runtime: URL? {
    guard case let .node(path, _, _)? = launch else { return nil }
    return URL(fileURLWithPath: path)
  }

  struct Identity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
  }

  static func resolve(_ file: URL, explicitSelection: Bool) -> Self? {
    let canonical = file.resolvingSymlinksInPath().path
    var info = stat()
    guard lstat(canonical, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          FileManager.default.isExecutableFile(atPath: canonical) else { return nil }
    let launch: Launch
    do {
      if let node = try QuotaProcess.automaticNode(file, explicitSelection: explicitSelection) {
        let path = node.resolvingSymlinksInPath().path
        var runtime = stat()
        guard lstat(path, &runtime) == 0, runtime.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        launch = .node(path: node.path, canonical: path,
                       identity: Identity(device: runtime.st_dev, inode: runtime.st_ino))
      } else {
        launch = .direct
      }
    } catch { return nil }
    return Self(command: file.path, canonical: canonical, explicitSelection: explicitSelection,
                identity: Identity(device: info.st_dev, inode: info.st_ino), launch: launch)
  }

  var file: URL { URL(fileURLWithPath: command) }
}

// Each check has its own permit. Keep the last cancellation check and
// posix_spawn ordered with respect to opt-out. Never hold the lock while
// resolving a path, waiting on a helper or contacting a provider.
final class QuotaReadPermit: @unchecked Sendable {
  private let lock = NSLock()
  private var stopped = false
  let approved: ApprovedTool?

  init(approved: ApprovedTool? = nil) { self.approved = approved }
  func cancel() { lock.withLock { stopped = true } }
  var cancelled: Bool { lock.withLock { stopped } }
  func check() throws {
    if cancelled { throw CancellationError() }
  }
  func validate(_ command: URL) throws {
    try check()
    if let approved, ApprovedTool.resolve(command, explicitSelection: approved.explicitSelection) != approved {
      throw CancellationError()
    }
  }
  func launching<T>(_ command: URL, executable: URL, _ launch: () throws -> T) throws -> T {
    // Recheck both identities and the exact mode used for this spawn.
    // A path-based spawn cannot guarantee an atomic file check.
    if let approved, executable.path != (approved.runtime ?? command).path { throw CancellationError() }
    try validate(command)
    return try whileAllowed(launch)
  }

  func whileAllowed<T>(_ action: () throws -> T) throws -> T {
    try lock.withLock {
      guard !stopped else { throw CancellationError() }
      return try action()
    }
  }
}

// Process-wide quit gate for automatic checks, manual checks and Ask.
// Owners keep exclusive reaping responsibility. Never retain raw PIDs here.
private final class CLILifetime: @unchecked Sendable {
  private let lock = NSLock()
  private var quitting = false
  private let running = DispatchGroup()

  func whileOpen<T>(_ action: () throws -> T) throws -> T {
    try lock.withLock {
      guard !quitting else { throw CancellationError() }
      return try action()
    }
  }

  func launch(_ action: () -> Int32) throws -> Int32 {
    // Count a launch before entering the kernel. A slow executable must
    // never hold the quit lock or delay cancellation of another worker.
    try whileOpen { running.enter() }
    let code = action()
    if code != 0 { running.leave() }
    return code
  }

  func finished() { running.leave() }

  func shutdown() -> Bool {
    lock.withLock { quitting = true }
    // Workers poll at most 100 ms at a time, with two 200 ms stop graces.
    return running.wait(timeout: .now() + .seconds(1)) == .success
  }
}

// One short-lived child per user request. Blocking work runs off the main
// thread. Bounded reads avoid both stalled helpers and unbounded output.
final class QuotaProcess {
  enum Failure: Error { case timeout, tooLarge, io }
  private static let lifetime = CLILifetime()
  @discardableResult static func shutdown() -> Bool { lifetime.shutdown() }

  private let permit: QuotaReadPermit?
  private let input = Pipe(), output = Pipe()
  private let deadline: DispatchTime
  private let directory: URL
  private let checkCancellation: () throws -> Void
  private var child: pid_t?
  private var exitStatus: Int32?
  private var stopped = false
  private var remaining = 1_048_576
  private var buffer = [UInt8](repeating: 0, count: 16384)

  private static let toolPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

  private static func header(_ file: URL, count: Int) throws -> Data {
    let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.io }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.io }
    return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: count) ?? Data()
  }

  private static func usesNode(_ file: URL) throws -> Bool {
    let prefix = Data("#!/usr/bin/env node".utf8)
    let bytes = try header(file, count: prefix.count + 2)
    return bytes.starts(with: prefix + Data([10])) || bytes == prefix + Data([13, 10])
  }

  // Pin the runtime normally chosen by /usr/bin/env on our fixed PATH too.
  static func automaticNode(_ script: URL, explicitSelection: Bool) throws -> URL? {
    guard try usesNode(script) else { return nil }
    if let sibling = try adjacentNode(script, explicitSelection: explicitSelection) { return sibling }
    for folder in toolPath.split(separator: ":") {
      let node = URL(fileURLWithPath: String(folder)).appendingPathComponent("node")
      if FileManager.default.isExecutableFile(atPath: node.path) {
        try verifyNativeNode(node)
        return node
      }
    }
    throw Failure.io
  }

  // npm often symlinks a script into an NVM bin directory. Keep the original
  // selection when locating its sibling Node. Never add that directory to PATH.
  static func adjacentNode(_ script: URL, explicitSelection: Bool) throws -> URL? {
    guard explicitSelection, script.isFileURL,
      ["codex", "claude", "agy"].contains(script.lastPathComponent)
    else { return nil }
    let folder = script.deletingLastPathComponent()
    guard !toolPath.split(separator: ":").contains(Substring(folder.path)) else { return nil }
    guard try usesNode(script) else { return nil }
    let node = folder.appendingPathComponent("node")
    var info = stat()
    guard lstat(node.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw Failure.io
    }
    // Only accept an executable regular file from a protected directory.
    // The user still needs to trust both the selected CLI and its runtime.
    var dir = stat()
    guard stat(folder.path, &dir) == 0,
      [info, dir].allSatisfy({
        ($0.st_uid == geteuid() || $0.st_uid == 0) && $0.st_mode & 0o022 == 0
      }),
      info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o6000 == 0,
      FileManager.default.isExecutableFile(atPath: node.path)
    else { throw Failure.io }
    try verifyNativeNode(node)
    return node
  }

  private static func verifyNativeNode(_ node: URL) throws {
    let bytes = try header(node, count: 4)
    guard
      // Little-endian 64-bit Mach-O or a universal binary.
      [
        Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xca, 0xfe, 0xba, 0xbe]),
        Data([0xca, 0xfe, 0xba, 0xbf]),
      ].contains(bytes)
    else { throw Failure.io }
  }

  init(
    _ executable: URL, _ arguments: [String], timeout: TimeInterval, explicitSelection: Bool = false,
    permit: QuotaReadPermit? = nil, checkCancellation: @escaping () throws -> Void = {}
  ) throws {
    self.permit = permit
    self.checkCancellation = { try permit?.check(); try checkCancellation() }
    try Self.lifetime.whileOpen {}
    try permit?.validate(executable)
    try checkCancellation()
    deadline = DispatchTime.now() + timeout
    let node: URL?
    if let approved = permit?.approved {
      guard approved.explicitSelection == explicitSelection else { throw CancellationError() }
      node = approved.runtime
    } else {
      node = try Self.adjacentNode(executable, explicitSelection: explicitSelection)
    }
    // A launch from a terminal can inherit a project directory and API
    // keys. Use a fresh, empty folder and minimal environment for every CLI.
    let files = FileManager.default
    directory = files.temporaryDirectory.appendingPathComponent(
      "OpsAsk-\(UUID().uuidString)", isDirectory: true)
    var environment = ProcessInfo.processInfo.environment.filter {
      ["USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR"].contains($0.key)
    }
    environment["HOME"] = files.homeDirectoryForCurrentUser.path
    environment["PATH"] = Self.toolPath
    environment["PWD"] = directory.path
    let writer = input.fileHandleForWriting.fileDescriptor
    guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0, fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
      fcntl(output.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) == 0
    else {
      throw Failure.io
    }
    try files.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
      try checkActive()
      child = try spawn(node ?? executable, node == nil ? arguments : [executable.path] + arguments,
                        environment: environment, permit: permit, command: executable)
      try? input.fileHandleForReading.close()
      try? output.fileHandleForWriting.close()
    } catch {
      try? files.removeItem(at: directory)
      throw error
    }
  }

  private func spawn(_ executable: URL, _ arguments: [String], environment: [String: String],
                     permit: QuotaReadPermit?, command: URL) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { throw Failure.io }
    defer { posix_spawn_file_actions_destroy(&actions) }
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else { throw Failure.io }
    defer { posix_spawnattr_destroy(&attributes) }
    let inputFD = input.fileHandleForReading.fileDescriptor
    let outputFD = output.fileHandleForWriting.fileDescriptor
    // Use the spelling available in the macOS 14 SDK as well as newer SDKs.
    guard inputFD > STDERR_FILENO, outputFD > STDERR_FILENO,
      posix_spawn_file_actions_addchdir_np(&actions, directory.path) == 0,
      // Establish the private group before the wrapper can fork. A zero
      // pgroup with SETPGROUP makes the spawned PID the new group ID.
      posix_spawnattr_setpgroup(&attributes, 0) == 0,
      posix_spawnattr_setflags(&attributes,
        Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_SETPGROUP)) == 0,
      posix_spawn_file_actions_adddup2(&actions, inputFD, STDIN_FILENO) == 0,
      posix_spawn_file_actions_adddup2(&actions, outputFD, STDOUT_FILENO) == 0,
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
      posix_spawn_file_actions_addclose(&actions, inputFD) == 0,
      posix_spawn_file_actions_addclose(&actions, outputFD) == 0
    else { throw Failure.io }
    var argv = ([executable.path] + arguments).map { strdup($0) }
    var env = environment.map { strdup("\($0.key)=\($0.value)") }
    defer { (argv + env).forEach { free($0) } }
    guard argv.allSatisfy({ $0 != nil }), env.allSatisfy({ $0 != nil }) else { throw Failure.io }
    argv.append(nil)
    env.append(nil)
    var pid: pid_t = 0
    try checkActive()
    func launch() -> Int32 { posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &env) }
    func trackedLaunch() throws -> Int32 { try Self.lifetime.launch(launch) }
    let code = try permit?.launching(command, executable: executable, trackedLaunch) ?? trackedLaunch()
    guard code == 0, pid > 1 else { throw Failure.io }
    return pid
  }

  private func checkActive() throws {
    try Self.lifetime.whileOpen {}
    try checkCancellation()
    guard DispatchTime.now() < deadline else { throw Failure.timeout }
  }

  func send(_ line: String) throws {
    try write(Data((line + "\n").utf8))
  }

  // The prompt is bounded to 8 KiB by Ask. Never block the caller on a
  // child which does not consume its input or fails to exit after EOF.
  func submit(_ data: Data) throws {
    try write(data)
    closeInput()
  }

  private func write(_ data: Data) throws {
    let fd = input.fileHandleForWriting.fileDescriptor
    try checkActive()
    try data.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try checkActive()
        // Only the nonblocking syscall is serialized with revocation.
        // Capture errno before releasing either lock. Wait outside both.
        func writeOnce() throws -> (Int, Int32) {
          try Self.lifetime.whileOpen {
            let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            return (n, errno)
          }
        }
        let (sent, error) = try permit?.whileAllowed(writeOnce) ?? writeOnce()
        if sent < 0 && (error == EAGAIN || error == EWOULDBLOCK || error == EINTR) {
          usleep(5_000)
          continue
        }
        guard sent > 0 else { throw Failure.io }
        offset += sent
      }
    }
  }

  func requireSuccess() throws {
    try checkActive()
    while try !reapIfExited() {
      try checkActive()
      usleep(10_000)
    }
    try checkActive()
    guard exitStatus == 0 else { throw Failure.io }
  }

  func closeInput() { try? input.fileHandleForWriting.close() }

  func next() throws -> Data? {
    while true {
      try checkActive()
      var fd = pollfd(
        fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
      let ready = poll(&fd, 1, 100)
      if ready == 0 || (ready < 0 && errno == EINTR) { continue }
      guard ready > 0 else { throw Failure.io }
      try checkActive()
      let count = Darwin.read(fd.fd, &buffer, buffer.count)
      if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
      guard count >= 0 else { throw Failure.io }
      if count == 0 { return nil }
      remaining -= count
      guard remaining >= 0 else { throw Failure.tooLarge }
      return Data(buffer.prefix(count))
    }
  }

  private func reapIfExited() throws -> Bool {
    guard let pid = child else { return true }
    // Observe exit without releasing the leader's PID. A wrapper can
    // exit first, leaving a worker (even one ignoring TERM) in its group.
    // Only this runner waits on this PID. Never signal after reaping it.
    var info = siginfo_t()
    while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
      if errno == EINTR { continue }
      if errno == ECHILD { child = nil }
      throw Failure.io
    }
    guard info.si_pid == pid else { return false }
    signalGroup(pid, SIGKILL)
    var code: Int32 = 0
    while true {
      switch waitpid(pid, &code, WNOHANG) {
      case 0: return false
      case pid:
        child = nil
        exitStatus = code
        return true
      default:
        if errno == EINTR { continue }
        if errno == ECHILD { child = nil }
        throw Failure.io
      }
    }
  }

  private func signalGroup(_ pid: pid_t, _ signal: Int32) {
    // The spawn attributes guarantee group ownership even if the leader
    // has become a zombie and getpgid(pid) no longer returns its group.
    guard pid > 1, pid == child, pid != getpgrp() else { return }
    kill(-pid, signal)
  }

  private func stopIfOwned(_ signal: Int32) {
    // This thread is the only waiter. Even if the child just exited,
    // its unreaped PID remains reserved until this runner waits for it.
    guard (try? reapIfExited()) == false, let pid = child else { return }
    signalGroup(pid, signal)
    let grace = DispatchTime.now() + .milliseconds(200)
    while DispatchTime.now() < grace && (try? reapIfExited()) == false {
      usleep(10_000)
    }
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    closeInput()
    try? output.fileHandleForReading.close()
    stopIfOwned(SIGTERM)
    stopIfOwned(SIGKILL)
    let scratch = directory
    if let pid = child {
      // An uninterruptible child can outlive the cleanup grace. Transfer
      // reaping ownership without blocking the UI or signaling any other PID.
      child = nil
      DispatchQueue.global(qos: .utility).async {
        var code: Int32 = 0
        while waitpid(pid, &code, 0) < 0 && errno == EINTR {}
        try? FileManager.default.removeItem(at: scratch)
        QuotaProcess.lifetime.finished()
      }
    } else {
      try? FileManager.default.removeItem(at: scratch)
      Self.lifetime.finished()
    }
  }
}
