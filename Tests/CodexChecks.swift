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

  static func checkApproval(in folder: URL) throws {
    let files = FileManager.default
    let cli = folder.appendingPathComponent("codex")
    let runtime = folder.appendingPathComponent("node")
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    func install(_ file: URL, _ bytes: Data) throws {
      try bytes.write(to: file, options: .atomic)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
    var launches = 0
    try install(cli, Data("direct".utf8))
    let direct = ApprovedTool.resolve(cli, explicitSelection: true)!
    let first = QuotaReadPermit(approved: direct)
    try first.validate(cli)
    try install(cli, Data("new".utf8))
    _ = try? first.launching(cli, executable: cli) { launches += 1 }
    precondition(launches == 0)

    // No fixture file is executed. Count only calls crossing the permit gate.
    let native = Data([0xcf, 0xfa, 0xed, 0xfe])
    try install(runtime, native)
    try install(cli, Data("#!/usr/bin/env node\n".utf8))
    let expected = ApprovedTool.resolve(cli, explicitSelection: true)!
    let saved = try JSONDecoder().decode(ApprovedTool.self, from: JSONEncoder().encode(expected))
    precondition(saved == expected && saved.runtime?.path == runtime.path)
    let permit = QuotaReadPermit(approved: saved)
    try permit.launching(cli, executable: runtime) { launches += 1 }
    _ = try? permit.launching(cli, executable: cli) { launches += 1 }
    precondition(launches == 1)
    try install(runtime, native)
    _ = try? permit.launching(cli, executable: runtime) { launches += 1 }
    precondition(launches == 1)
    let updated = ApprovedTool.resolve(cli, explicitSelection: true)!
    let current = QuotaReadPermit(approved: updated)
    let writer = try FileHandle(forWritingTo: cli)
    try writer.write(contentsOf: Data("direct".utf8))
    try writer.close()
    let changed = ApprovedTool.resolve(cli, explicitSelection: true)!
    precondition(changed.identity == updated.identity && changed.launch != updated.launch)
    _ = try? current.launching(cli, executable: runtime) { launches += 1 }
    precondition(launches == 1)
    print("Synthetic CLI replacement, launch mode and runtime identity checks passed")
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
    try checkApproval(in: root)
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
    // A second, independent check must survive cancellation of a wrapper.
    let other = try QuotaProcess(URL(fileURLWithPath: "/bin/cat"), [], timeout: 8)
    defer { other.stop() }
    for wrapper in ["wait", "exit 0"] {
      // The worker inherits ignored TERM and keeps stdout open. In the
      // second case the coordinator is already a zombie at revocation.
      try mock("""
        trap '' TERM
        /bin/sleep 6 &
        worker=$!
        trap - TERM
        echo "$$ $worker"
        \(wrapper)
        """)
      let permit = QuotaReadPermit()
      let task = try QuotaProcess(fake, [], timeout: 3, permit: permit)
      defer { task.stop() }
      var ready = Data()
      while !ready.contains(10), let part = try task.next() { ready.append(part) }
      let pids = String(decoding: ready, as: UTF8.self).split(whereSeparator: { $0.isWhitespace })
        .compactMap { pid_t($0) }
      precondition(pids.count == 2 && pids.allSatisfy { $0 > 1 })
      let leader = pids[0], worker = pids[1]
      precondition(leader != getpgrp() && getpgid(worker) == leader)
      if wrapper == "exit 0" {
        var info = siginfo_t()
        let by = DispatchTime.now() + .seconds(1)
        repeat {
          precondition(waitid(P_PID, id_t(leader), &info, WEXITED | WNOHANG | WNOWAIT) == 0)
          if info.si_pid == leader { break }
          usleep(10_000)
        } while DispatchTime.now() < by
        precondition(info.si_pid == leader)
      }
      permit.cancel()
      do {
        _ = try task.next()
        fatalError("Cancelled wrapper continued reading")
      } catch is CancellationError {}
      task.stop()
      let deadline = DispatchTime.now() + .seconds(1)
      while kill(worker, 0) == 0 && DispatchTime.now() < deadline { usleep(10_000) }
      for pid in pids {
        precondition(kill(pid, 0) == -1 && errno == ESRCH, "Wrapper or worker survived")
      }
      try other.send("alive")
      let echo = try other.next()
      precondition(echo == Data("alive\n".utf8))
    }
    other.stop()

    // Cancel after checkActive's permit check, immediately before write.
    let revoke = QuotaReadPermit()
    var writing = false
    var checks = 0
    let cat = URL(fileURLWithPath: "/bin/cat")
    let gated = try QuotaProcess(cat, [], timeout: 2, permit: revoke) {
      if writing {
        checks += 1
        if checks == 2 { revoke.cancel() }
      }
    }
    defer { gated.stop() }
    writing = true
    do {
      try gated.send("must not reach the helper")
      fatalError("Write crossed revocation")
    } catch is CancellationError {}
    precondition(checks == 2)
    gated.stop()

    // Quit must also stop workers without a quota permit (Ask), while
    // preserving each worker's exclusive ownership of its child.
    try mock("trap '' TERM\necho $$\nexec /bin/sleep 8")
    let workers = DispatchGroup()
    let started = DispatchGroup()
    for permit: QuotaReadPermit? in [nil, QuotaReadPermit()] {
      started.enter()
      workers.enter()
      DispatchQueue.global().async {
        defer { workers.leave() }
        let task = try! QuotaProcess(fake, [], timeout: 5, permit: permit)
        defer { task.stop() }
        let ready = try! task.next()!
        let pid = pid_t(String(decoding: ready, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
        precondition(pid > 1 && getpgid(pid) == pid)
        started.leave()
        do {
          _ = try task.next()
          fatalError("Worker did not observe shutdown")
        } catch is CancellationError {
          task.stop()
          precondition(kill(pid, 0) == -1 && errno == ESRCH)
        } catch { fatalError("Unexpected shutdown error") }
      }
    }
    precondition(started.wait(timeout: .now() + .seconds(3)) == .success)
    let quitting = DispatchTime.now()
    precondition(QuotaProcess.shutdown())
    precondition(DispatchTime.now() < quitting + .seconds(2))
    precondition(workers.wait(timeout: .now() + .seconds(1)) == .success)
    do {
      let unexpected = try QuotaProcess(cat, [], timeout: 1)
      unexpected.stop()
      fatalError("Launch after shutdown")
    } catch is CancellationError {}
    print("Codex synthetic detection, limits, RPC, timeout, isolated cancellation, write revocation and quit passed")
  }
}
