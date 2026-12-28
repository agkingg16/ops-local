import Darwin
import Foundation

@main
enum GeminiStatusChecks {
  static func expect(_ expected: GeminiError, _ block: () throws -> CodexUsage) {
    do {
      _ = try block()
      fatalError("Expected \(expected)")
    } catch let error as GeminiError {
      precondition(error == expected && !error.localizedDescription.contains("sensitive"))
    } catch { fatalError("Unexpected error") }
  }

  static func main() async throws {
    let payload = """
      {"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"description":"sensitive","groups":[
        {"name":"Gemini Models","buckets":[
           {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.98,"reset_time":"2031-04-18T11:30:00Z"},
           {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"2031-04-18T11:30:00.000Z"}]},
        {"name":"Claude and GPT models","buckets":[
           {"id":"3p-weekly","window":"weekly","remaining_fraction":0},
           {"id":"3p-5h","window":"5h","remaining_fraction":0.751}]},
        {"name":"sensitive","buckets":[{"id":"sensitive","window":"weekly","remaining_fraction":0.5}]}]}}}
      """
    let usage = try GeminiStatus.parse(Data(payload.utf8))
    precondition(usage.windows.map(\.usedPercent) == [2, 0, 100, 24.9])
    precondition(usage.windows.map(\.windowMinutes) == [10080, 300, 10080, 300])
    precondition(usage.windows[0].label.contains("Gemini"))
    precondition(usage.windows[2].label.contains("Claude & GPT"))
    precondition(usage.windows[0].resetsAt != nil && usage.windows[1].resetsAt != nil)
    precondition(usage.windows[3].resetsAt == nil && usage.resetCredits == nil)
    precondition(!String(describing: usage).contains("sensitive"))
    for invalid in ["-1", "1.01", "true"] {
      expect(.invalid) {
        try GeminiStatus.parse(Data(payload.replacingOccurrences(of: "0.98", with: invalid).utf8))
      }
    }
    expect(.invalid) {
      try GeminiStatus.parse(Data(payload.replacingOccurrences(of: "usage", with: "other").utf8))
    }
    expect(.unavailable) {
      try GeminiStatus.parse(Data(#"{"status":"ERROR","detail":"sensitive"}"#.utf8))
    }
    expect(.noLimits) {
      try GeminiStatus.parse(
        Data(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[]}}}"#.utf8))
    }
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(
      "ops-agy-checks-\(UUID().uuidString)")
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    let fake = root.appendingPathComponent("fake")
    precondition(GeminiStatus.detect(executable: fake) == nil)
    let script =
      "#!/bin/sh\n[ \"$#\" -eq 2 ] && [ \"$1\" = usage ] && [ \"$2\" = --json ] || exit 1\ncat <<'EOF'\n\(payload)\nEOF\n"
    try script.write(to: fake, atomically: true, encoding: .utf8)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    let result = await withCheckedContinuation { done in
      GeminiStatus.read(executable: fake) { response in
        MainActor.preconditionIsolated()
        done.resume(returning: response)
      }
    }
    let quota = try result.get()
    precondition(quota.windows.count == 4)
    print("Gemini synthetic CLI, usage fractions, groups, redaction and error checks passed")
  }
}
