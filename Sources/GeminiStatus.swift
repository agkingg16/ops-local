import Foundation

enum GeminiError: LocalizedError {
  case missing, launch, timedOut, unavailable, noLimits, invalid

  var errorDescription: String? {
    switch self {
    case .missing: return "Install the Antigravity CLI (agy) or choose its executable."
    case .launch: return "Couldn’t run agy. Check the selected executable."
    case .timedOut: return "The agy usage check timed out. Try again."
    case .unavailable: return "Check your Antigravity sign-in and connection."
    case .noLimits: return "Antigravity reported no supported usage windows."
    case .invalid: return "Couldn’t read usage. Check that agy supports usage --json."
    }
  }
}

// Optional local Antigravity CLI. No prompts, credential files or persistent cache.
enum GeminiStatus {
  static func detect(executable: URL? = nil) -> URL? {
    let files = FileManager.default
    let candidates =
      executable.map { [$0] } ?? [
        files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy"),
        URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
        URL(fileURLWithPath: "/usr/local/bin/agy"),
      ]
    for candidate in candidates where candidate.isFileURL {
      let resolved = candidate.resolvingSymlinksInPath()
      if files.isExecutableFile(atPath: resolved.path),
        (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      {
        return candidate
      }
    }
    return nil
  }

  static func read(
    executable: URL? = nil, explicitSelection: Bool = false,
    permit: QuotaReadPermit? = nil,
    completion: @escaping @MainActor @Sendable (Result<CodexUsage, GeminiError>) -> Void
  ) {
    DispatchQueue.global(qos: .utility).async {
      let result: Result<CodexUsage, GeminiError>
      do {
        try permit?.check()
        guard let file = detect(executable: executable) else { throw GeminiError.missing }
        result = .success(try fetch(file, explicitSelection: explicitSelection, permit: permit))
      } catch {
        result = .failure(error as? GeminiError ?? .unavailable)
      }
      DispatchQueue.main.async { completion(result) }
    }
  }

  static func fetch(_ executable: URL, timeout: TimeInterval = 15, explicitSelection: Bool = false,
                    permit: QuotaReadPermit? = nil)
    throws -> CodexUsage
  {
    let child: QuotaProcess
    do {
      child = try QuotaProcess(
        executable, ["usage", "--json"], timeout: timeout, explicitSelection: explicitSelection,
        permit: permit)
    } catch {
      throw GeminiError.launch
    }
    defer { child.stop() }
    child.closeInput()
    var data = Data()
    do {
      while let chunk = try child.next() { data.append(chunk) }
      try child.requireSuccess()
    } catch QuotaProcess.Failure.timeout { throw GeminiError.timedOut } catch QuotaProcess.Failure
      .io
    { throw GeminiError.unavailable } catch { throw GeminiError.invalid }
    guard !data.isEmpty else { throw GeminiError.unavailable }
    return try parse(data)
  }

  private struct Response: Decodable {
    struct Bucket: Decodable {
      let id, window: String?
      let remaining_fraction: Double?
      let reset_time: String?
    }
    struct Group: Decodable { let buckets: [Bucket] }
    struct Payload: Decodable { let groups: [Group] }
    struct Command: Decodable {
      let name: String
      let data: Payload?
    }
    let status: String
    let command: Command?
  }

  static func parse(_ data: Data) throws -> CodexUsage {
    guard let payload = try? JSONDecoder().decode(Response.self, from: data) else {
      throw GeminiError.invalid
    }
    guard payload.status == "SUCCESS" else { throw GeminiError.unavailable }
    guard let command = payload.command, command.name == "usage", let details = command.data else {
      throw GeminiError.invalid
    }
    let normal = ISO8601DateFormatter()
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var windows = [CodexWindow]()
    for group in details.groups {
      for bucket in group.buckets {
        guard let id = bucket.id, let duration = bucket.window,
          let fraction = bucket.remaining_fraction
        else { continue }
        let label: String
        switch id {
        case "gemini-weekly", "gemini-5h": label = "Gemini"
        case "3p-weekly", "3p-5h": label = "Claude & GPT"
        default: continue
        }
        guard id.hasSuffix("-" + duration), (0...1).contains(fraction) else {
          throw GeminiError.invalid
        }
        var reset: Date?
        if let raw = bucket.reset_time {
          reset = normal.date(from: raw) ?? fractional.date(from: raw)
          guard reset != nil else { throw GeminiError.invalid }
        }
        let weekly = duration == "weekly"
        windows.append(
          CodexWindow(
            label: label + (weekly ? " · Weekly" : " · 5-hour"),
            usedPercent: ((1 - fraction) * 10000).rounded() / 100,
            resetsAt: reset, windowMinutes: weekly ? 10080 : 300))
      }
    }
    guard !windows.isEmpty else { throw GeminiError.noLimits }
    return CodexUsage(windows: windows, observedAt: Date(), resetCredits: nil)
  }
}
