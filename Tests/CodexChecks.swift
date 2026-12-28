import Darwin
// Standalone synthetic tests. Never resolves or invokes a real Codex installation.
import Foundation

@main
enum CodexChecks {
  static func expect(_ expected: CodexError, _ block: () throws -> CodexUsage) {
    do {
      _ = try block()
      fatalError("Expected \(expected)")
    } catch let error as CodexError {
      precondition(error == expected && !error.localizedDescription.contains("sensitive"))
    } catch { fatalError("Unexpected error \(error)") }
  }

  static func main() async throws {
    let single =
      #"{"accountId":"sensitive","rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1900000000},"secondary":null},"rateLimitResetCredits":{"availableCount":2,"credits":null}}"#
    let sample = try CodexConnector.parse(Data(single.utf8))
    precondition(sample.windows.count == 1 && sample.resetCredits == 2)
    precondition(!sample.isCurrent(at: sample.observedAt - 1))
    precondition(sample.isCurrent(at: sample.observedAt))
    precondition(sample.isCurrent(at: sample.observedAt + 899))
    precondition(!sample.isCurrent(at: sample.observedAt + 900))
    precondition(sample.windows[0].resetsAt?.timeIntervalSince1970 == 1_900_000_000)
    precondition(sample.windows[0].usedPercent == 0 && sample.windows[0].label == "5-hour limit")
    let grouped =
      #"{"rateLimits":{"primary":{"usedPercent":87}},"rateLimitsByLimitId":{"sensitive":{"primary":{"usedPercent":9.5}},"codex":{"primary":null,"secondary":{"usedPercent":100,"windowDurationMins":10080}}}}"#
    let multi = try CodexConnector.parse(Data(grouped.utf8))
    precondition(multi.windows.map(\.usedPercent) == [100, 9.5] && multi.resetCredits == nil)
    precondition(multi.windows[0].label == "Weekly limit" && multi.windows[1].resetsAt == nil)
    precondition(!String(describing: multi).contains("sensitive"))
    let emptyMap = #"{"rateLimitsByLimitId":{},"rateLimits":{"secondary":{"usedPercent":42}}}"#
    let fallback = try CodexConnector.parse(Data(emptyMap.utf8))
    precondition(fallback.windows.first?.usedPercent == 42)
    expect(.noLimits) { try CodexConnector.parse(Data(#"{"rateLimits":{"primary":null}}"#.utf8)) }
    for invalid in ["-1", "101", "true", "null"] {
      expect(.malformed) {
        try CodexConnector.parse(
          Data("{\"rateLimits\":{\"primary\":{\"usedPercent\":\(invalid)}}}".utf8))
      }
    }

    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(
      "ops-codex-checks-\(UUID().uuidString)")
    let bundle = root.appendingPathComponent("Codex.app")
    let fake = bundle.appendingPathComponent("Contents/Resources/codex")
    try files.createDirectory(
      at: fake.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    precondition(CodexConnector.detect(executable: bundle) == nil)
    precondition(CodexConnector.detect(executable: root) == nil)
    func mock(_ body: String) throws {
      try ("#!/bin/sh\n" + body + "\n").write(to: fake, atomically: true, encoding: .utf8)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    }
    // A strict fixture enforces the entire allowlist of outbound messages.
    let handshake = #"""
      [ "$#" -eq 1 ] && [ "$1" = "app-server" ] || exit 3
      IFS= read -r init
      [ "$init" = '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"ops_local","version":"1.0.0"}}}' ] || exit 4
      echo '{"method":"notice","params":{"account":"sensitive"}}'
      echo '{"id":1,"result":{"private":"sensitive"}}'
      IFS= read -r ready
      [ "$ready" = '{"method":"initialized","params":{}}' ] || exit 5
      IFS= read -r limits
      [ "$limits" = '{"id":2,"method":"account/rateLimits/read","params":{}}' ] || exit 6
      """#
    try mock(handshake + "\necho '{\"id\":2,\"result\":\(single)}'")
    precondition(CodexConnector.detect(executable: bundle) == fake)
    precondition(CodexConnector.detect(executable: fake) == fake)
    let response = await withCheckedContinuation { continuation in
      CodexConnector.read(executable: bundle) { result in
        MainActor.preconditionIsolated()
        continuation.resume(returning: result)
      }
    }
    let quota = try response.get()
    precondition(quota.resetCredits == 2)
    try mock(
      handshake + "\necho '{\"id\":2,\"error\":{\"code\":-32601,\"message\":\"sensitive\"}}'")
    expect(.unsupported) { try CodexConnector.fetch(fake, timeout: 2) }
    try mock("echo malformed")
    expect(.malformed) { try CodexConnector.fetch(fake, timeout: 2) }
    try mock("exit 0")
    expect(.closed) { try CodexConnector.fetch(fake, timeout: 2) }
    try mock("trap '' TERM\nexec /bin/sleep 10")
    let start = Date()
    expect(.timedOut) { try CodexConnector.fetch(fake, timeout: 0.25) }
    precondition(Date().timeIntervalSince(start) < 2)
    print("Codex synthetic detection, limits, RPC, errors and timeout checks passed")
  }
}
