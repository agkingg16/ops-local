import Darwin
import Foundation

// Opt-in Claude Code status-line input. Neither the raw payload nor account
// identifiers are written to disk. Only this app's own snapshot is read.
enum ClaudeStatus {
  private static var file: URL { liveState.appendingPathComponent("claude-limits.json") }
  private static let limit = 1_048_576

  private struct Input: Decodable {
    let rate_limits: [String: Window]?
    private enum Keys: String, CodingKey { case rate_limits }
    private enum Bucket: String, CodingKey { case five_hour, seven_day, spend_limit }
    init(from decoder: Decoder) throws {
      let root = try decoder.container(keyedBy: Keys.self)
      let limits = try root.nestedContainer(keyedBy: Bucket.self, forKey: .rate_limits)
      var selected: [String: Window] = [:]
      for key in [Bucket.five_hour, .seven_day, .spend_limit] {
        if let window = try? limits.decode(Window.self, forKey: key) {
          selected[key.rawValue] = window
        }
      }
      rate_limits = selected
    }
  }

  private struct Window: Codable {
    let used_percentage: Double
    let resets_at: Double
  }

  private struct Snapshot: Codable {
    let observedAt: Double
    let limits: [String: Window]

    func usage(at now: Date) -> CodexUsage? {
      guard observedAt > 0, (0..<900).contains(now.timeIntervalSince1970 - observedAt) else { return nil }
      let names: [(String, String, Int?)] = [
        ("five_hour", "5-hour limit", 300),
        ("seven_day", "Weekly limit", 10080),
        ("spend_limit", "Spend limit", nil),
      ]
      let windows: [CodexWindow] = names.compactMap { key, label, minutes in
        guard let window = limits[key],
          (0...100).contains(window.used_percentage),
          window.resets_at > now.timeIntervalSince1970,
          window.resets_at <= 253_402_300_799
        else { return nil }
        return CodexWindow(
          label: label, usedPercent: window.used_percentage,
          resetsAt: Date(timeIntervalSince1970: window.resets_at), windowMinutes: minutes)
      }
      guard !windows.isEmpty else { return nil }
      return CodexUsage(
        windows: windows, observedAt: Date(timeIntervalSince1970: observedAt),
        resetCredits: nil)
    }
  }

  static func latest() -> CodexUsage? {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
      info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o077 == 0, info.st_size > 0, info.st_size <= 4096
    else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard let bytes = try? handle.read(upToCount: 4096), bytes.count == info.st_size,
      let snapshot = try? JSONDecoder().decode(Snapshot.self, from: bytes)
    else { return nil }
    return snapshot.usage(at: Date())
  }

  static func record(_ bytes: Data, now: Date = Date()) -> String {
    guard bytes.count <= limit,
      let payload = try? JSONDecoder().decode(Input.self, from: bytes),
      let limits = payload.rate_limits
    else { return "Claude Code" }
    let valid = limits.filter { (_, window) in
      (0...100).contains(window.used_percentage) && window.resets_at > now.timeIntervalSince1970
        && window.resets_at <= 253_402_300_799
    }
    let snapshot = Snapshot(observedAt: now.timeIntervalSince1970, limits: valid)
    guard let usage = snapshot.usage(at: now) else { return "Claude Code" }
    do {
      try prepareStorage()
      try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    } catch { return "Claude Code · Usage could not be saved" }
    return
      (["Claude Code"]
      + usage.windows.map {
        let label = $0.windowMinutes == 300 ? "5h" : ($0.windowMinutes == 10080 ? "Week" : "Spend")
        return "\(label) \(Int($0.usedPercent.rounded()))%"
      }).joined(separator: " · ")
  }

  #if OPS_TEST
  static func testFreshness() {
    let observed = 1_800_000_000.0
    let snapshot = Snapshot(observedAt: observed, limits: [
      "five_hour": Window(used_percentage: 0, resets_at: observed + 60),
      "seven_day": Window(used_percentage: 53, resets_at: observed + 86400)
    ])
    let now = Date(timeIntervalSince1970: observed)
    precondition(snapshot.usage(at: now.addingTimeInterval(-1)) == nil)
    precondition(snapshot.usage(at: now)?.windows.count == 2)
    precondition(snapshot.usage(at: now.addingTimeInterval(60))?.windows.count == 1)
    precondition(snapshot.usage(at: now.addingTimeInterval(899)) != nil)
    precondition(snapshot.usage(at: now.addingTimeInterval(900)) == nil)
  }
  #endif

  static func capture() {
    guard isatty(STDIN_FILENO) == 0 else {
      print("Claude Code")
      return
    }
    var bytes = Data()
    do {
      while bytes.count <= limit,
        let part = try FileHandle.standardInput.read(upToCount: 16384), !part.isEmpty
      {
        bytes.append(part)
      }
      print(record(bytes))
    } catch { print("Claude Code") }
  }
}
