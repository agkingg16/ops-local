import Darwin
import Foundation

@main
enum ClaudeStatusChecks {
  static func main() throws {
    #if OPS_TEST
      umask(0o077)
      defer { try? FileManager.default.removeItem(at: liveState) }
      precondition(ClaudeStatus.latest() == nil)
      let now = Int(Date().timeIntervalSince1970)
      let payload = """
        {"cwd":"private", "account":{"email":"private"}, "model":{"id":"private"},
         "transcript_path":"private", "rate_limits":{
             "five_hour":{"used_percentage":0,"resets_at":\(now+3600),"detail":"private"},
             "seven_day":{"used_percentage":42.75,"resets_at":\(now+86400)},
             "secret_window":{"used_percentage":18,"resets_at":\(now+1234)}}}
        """
      precondition(ClaudeStatus.record(Data(payload.utf8)) == "Claude Code · 5h 0% · Week 43%")
      let latest = ClaudeStatus.latest()
      precondition(latest?.windows.map(\.usedPercent) == [0, 42.75])
      precondition(latest?.windows.first?.resetsAt?.timeIntervalSince1970 == Double(now + 3600))
      let file = liveState.appendingPathComponent("claude-limits.json")
      let saved = try Data(contentsOf: file)
      let text = String(decoding: saved, as: UTF8.self)
      precondition(!text.contains("private") && !text.contains("secret_window"))
      for invalid in [
        "", "{}", "null", "{\"rate_limits\":{}}", String(repeating: "x", count: 1_048_577),
      ] {
        precondition(ClaudeStatus.record(Data(invalid.utf8)) == "Claude Code")
      }
      let unchanged = try Data(contentsOf: file)
      precondition(unchanged == saved)
      let partial = """
        {"rate_limits":{"five_hour":{"used_percentage":true,"resets_at":\(now+300)},
            "seven_day":{"used_percentage":101,"resets_at":\(now+3600)},
            "spend_limit":{"used_percentage":33,"resets_at":\(now+86400),"used_usd":40}}}
        """
      precondition(ClaudeStatus.record(Data(partial.utf8)) == "Claude Code · Spend 33%")
      precondition(ClaudeStatus.latest()?.windows.count == 1)
      let old = #"{"rate_limits":{"five_hour":{"used_percentage":55,"resets_at":1600000001}}}"#
      _ = ClaudeStatus.record(Data(old.utf8), now: Date(timeIntervalSince1970: 1_600_000_000))
      precondition(ClaudeStatus.latest() == nil)
      try saved.write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
      precondition(ClaudeStatus.latest() == nil)
      print("Claude status capture, allowlist, expiry and private file checks passed")
    #else
      fatalError("Run only with -D OPS_TEST for isolated storage")
    #endif
  }
}
