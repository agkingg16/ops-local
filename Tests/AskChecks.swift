import Foundation
import Darwin

// Never resolves a provider or submits a live request. Mock children verify
// that the bytes displayed are the bytes received through stdin only.
@main
enum AskChecks {
  // This test binary doubles as a synthetic native runtime. It never starts
  // a real AI service, shell profile or installed Node executable.
  static func mockRuntime() {
    let args = CommandLine.arguments
    let entry = URL(fileURLWithPath: args[1])
    let folder = entry.deletingLastPathComponent().path
    precondition(!ProcessInfo.processInfo.environment["PATH"]!.contains(folder))
    precondition(!args.contains("from stdin"))
    if entry.lastPathComponent == "agy" {
      precondition(Array(args.dropFirst(2)) == ["usage", "--json"])
      print(
        #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}]}]}}}"#
      )
    } else if args.last == "app-server" {
      precondition(entry.lastPathComponent == "codex")
      precondition(readLine()?.contains("initialize") == true)
      print(#"{"id":1,"result":{}}"#)
      fflush(stdout)
      precondition(readLine()?.contains("initialized") == true)
      precondition(readLine()?.contains("account/rateLimits/read") == true)
      print(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":20}}}}"#)
    } else {
      precondition(
        Array(args.dropFirst(2))
          == (entry.lastPathComponent == "claude"
            ? AskProvider.claude.arguments : AskProvider.codex.arguments))
      print(readLine() ?? "empty")
    }
  }

  static func nodeChecks(_ root: URL) throws {
    let fs = FileManager.default
    let folder = root.appendingPathComponent("version with spaces/bin")
    try fs.createDirectory(
      at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let runtime = folder.appendingPathComponent("node")
    let script = root.appendingPathComponent("cli.js")
    let codex = folder.appendingPathComponent("codex")
    let claude = folder.appendingPathComponent("claude")
    let agy = folder.appendingPathComponent("agy")
    for entry in [codex, claude, agy] {
      try fs.createSymbolicLink(at: entry, withDestinationURL: script)
    }
    try Data("#!/usr/bin/env node\n// placeholder".utf8).write(to: script)
    try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let missing = try QuotaProcess.adjacentNode(codex, explicitSelection: true)
    precondition(missing == nil)
    try fs.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: runtime)
    try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
    let automatic = try QuotaProcess.adjacentNode(codex, explicitSelection: false)
    precondition(automatic == nil)
    let quota = try CodexConnector.fetch(codex, timeout: 5, explicitSelection: true)
    precondition(quota.windows.first?.usedPercent == 20)
    let gemini = try GeminiStatus.fetch(agy, timeout: 5, explicitSelection: true)
    precondition(gemini.windows.first?.usedPercent == 50)
    for target in AskProvider.cliProviders {
      let reply = try AskRequest.run(
        target, executable: target == .codex ? codex : claude, text: "from stdin", timeout: 5,
        explicitSelection: true)
      precondition(reply == "from stdin")
    }
    try Data("#!/usr/bin/env node-extra\n".utf8).write(to: script)
    let other = try QuotaProcess.adjacentNode(codex, explicitSelection: true)
    precondition(other == nil)
    try Data("#!/usr/bin/env node\n".utf8).write(to: script)
    try fs.setAttributes([.posixPermissions: 0o777], ofItemAtPath: runtime.path)
    do {
      _ = try QuotaProcess.adjacentNode(codex, explicitSelection: true)
      fatalError("Unsafe binary accepted")
    } catch QuotaProcess.Failure.io {}
    try fs.removeItem(at: runtime)
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: runtime)
    try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runtime.path)
    do {
      _ = try QuotaProcess.adjacentNode(codex, explicitSelection: true)
      fatalError("Non-native runtime accepted")
    } catch QuotaProcess.Failure.io {}
    print(
      "Explicit Node shim selection, native runtime, quota, Ask, PATH isolation and unsafe path checks passed"
    )
  }

  static func cancellationChecks(_ folder: URL) async throws {
    let files = FileManager.default
    let command = folder.appendingPathComponent("cancellation-fixture")
    let marker = folder.appendingPathComponent("cancellation.pid")
    let markerPath = marker.path.replacingOccurrences(of: "'", with: "'\\''")
    func install(_ body: String) throws {
      try ("#!/bin/sh\n" + body + "\n").write(to: command, atomically: true, encoding: .utf8)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
    }
    func expectCancellation(_ request: Task<String, Error>) async throws {
      do {
        _ = try await request.value
        fatalError("Cancelled request returned a reply")
      } catch is CancellationError {}
    }

    try install("printf '%s\\n' \"$$\" > '\(markerPath)'; echo unexpected")
    let gate = AsyncStream<Void>.makeStream()
    let beforeSpawn = Task {
      for await _ in gate.stream {}
      return try await AskRequest.runCLI(.codex, executable: command, text: "fixture payload")
    }
    beforeSpawn.cancel()
    gate.continuation.finish()
    try await expectCancellation(beforeSpawn)
    precondition(!files.fileExists(atPath: marker.path))

    for behavior in ["", "printf 'partial'; exec 1>&-"] {
      try install("""
        trap '' TERM
        IFS= read -r payload
        [ "$payload" = 'fixture payload' ] || exit 1
        \(behavior)
        printf '%s\\n' "$$" > '\(markerPath)'
        while :; do :; done
        """)
      let request = Task {
        try await AskRequest.runCLI(.claude, executable: command, text: "fixture payload", timeout: 12)
      }
      defer { request.cancel() }
      let readyBy = ContinuousClock.now + .seconds(4)
      var pid: pid_t?
      while pid == nil && ContinuousClock.now < readyBy {
        if let text = try? String(contentsOf: marker, encoding: .utf8) {
          pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if pid == nil { try await Task.sleep(for: .milliseconds(10)) }
      }
      guard let pid, pid > 1 else { fatalError("Synthetic child never read its request") }
      let started = ContinuousClock.now
      request.cancel()
      try await expectCancellation(request)
      precondition(ContinuousClock.now - started < .seconds(2))
      precondition(kill(pid, 0) == -1 && errno == ESRCH, "Expected only the launched fixture child to be reaped")
      try files.removeItem(at: marker)
    }

    try install("while :; do :; done")
    let blocked = try QuotaProcess(command, [], timeout: 0.4)
    defer { blocked.stop() }
    do {
      try blocked.submit(Data(repeating: 120, count: 1_048_576))
      fatalError("Expected blocked stdin to time out")
    } catch QuotaProcess.Failure.timeout {}
    blocked.stop()

    try install("while :; do printf '%01024d' 0; done")
    do {
      _ = try await AskRequest.runCLI(.codex, executable: command, text: "fixture payload", timeout: 4)
      fatalError("Expected excessive output to fail")
    } catch QuotaProcess.Failure.tooLarge {}

    try install("cat")
    let reply = try await AskRequest.runCLI(.codex, executable: command, text: "fresh fixture payload")
    precondition(reply == "fresh fixture payload")
    print("Ask cancellation before launch and during read and exit waits, owned reap, I/O limits and retry passed")
  }

  static func main() async throws {
    if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "node" {
      mockRuntime()
      return
    }

    precondition(AskRequest.snapshot(cpu: nil, ram: 3) == nil)
    precondition(AskRequest.snapshot(cpu: 25, ram: .infinity) == nil)
    precondition(AskRequest.snapshot(cpu: 101, ram: 9) == nil)
    let sample = AskRequest.snapshot(cpu: 25.5, ram: 9.5)
    await MainActor.run {
      let now = Date.now.timeIntervalSince1970
      AIWindow.update(cpu: 25.5, ram: 9.5, measuredAt: now)
      let frozen = AIWindow.snapshot
      precondition(frozen?.text == sample)
      AIWindow.update(cpu: nil, ram: 9.5, measuredAt: now)
      precondition(AIWindow.snapshot == nil && frozen?.text == sample)
      for time in [now - 31, now + 300] {
        AIWindow.update(cpu: 25.5, ram: 9.5, measuredAt: time)
        precondition(AIWindow.snapshot == nil)
      }
    }
    let reading = AskReading(at: Date(timeIntervalSince1970: 100), text: sample!)
    precondition(reading.current(at: Date(timeIntervalSince1970: 129)))
    precondition(!reading.current(at: Date(timeIntervalSince1970: 130)))
    precondition(!reading.current(at: Date(timeIntervalSince1970: 99)))
    precondition(sample == "CPU usage: 25.5%\nRAM in use: 9.50 GiB")
    precondition(AskRequest.payload("   ", snapshot: sample).isEmpty)
    let question = "Question: $HOME 'quotes' & permissions?\nעברית"
    precondition(AskRequest.payload(question, snapshot: nil) == question)
    let payload = AskRequest.payload(question, snapshot: sample)
    precondition(payload == question + "\n\n" + sample!)
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(
      "ops-ask-check-\(UUID().uuidString)")
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let oldMask = umask(0o077)
    var library = try QuestionLibrary(profile: folder)
    let entry = SavedQuestion(title: "Personal", question: question)
    try library.add(entry)
    let saved = folder.appendingPathComponent("questions.json")
    let metadata = try files.attributesOfItem(atPath: saved.path)
    precondition((metadata[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    var restored = try QuestionLibrary(profile: folder)
    precondition(restored.items == [entry])
    let other = folder.appendingPathComponent("other")
    try files.createDirectory(at: other, withIntermediateDirectories: false)
    let separate = try QuestionLibrary(profile: other)
    precondition(separate.items.isEmpty)
    for bad in [SavedQuestion(title: "personal", question: "duplicate"),
                SavedQuestion(title: "Long", question: String(repeating: "é", count: 4097)),
                SavedQuestion(title: "", question: "test")] {
      precondition((try? restored.add(bad)) == nil)
    }
    try restored.remove(entry)
    precondition(restored.items.isEmpty)
    precondition((try? library.add(SavedQuestion.examples[0])) == nil)
    for n in 1...QuestionLibrary.limit {
      try restored.add(SavedQuestion(title: "Test \(n)", question: "test"))
    }
    precondition((try? restored.add(entry)) == nil)
    let firstFour = Array(restored.items.suffix(4))
    for item in firstFour { try restored.togglePin(item) }
    precondition(restored.pinCount == 4)
    let fifth = restored.items[0]
    precondition((try? restored.togglePin(fifth)) == nil)
    let pinned = try QuestionLibrary(profile: folder)
    precondition(pinned.ordered.prefix(4).map(\.id) == firstFour.map(\.id))
    precondition(pinned.ordered[4] == fifth)
    let otherCheck = try QuestionLibrary(profile: other)
    precondition(otherCheck.pinCount == 0)
    try restored.togglePin(pinned.ordered[0])
    try restored.togglePin(fifth)
    precondition(restored.ordered[0].id == fifth.id)
    let oldItem = restored.ordered[0]
    let beforeEdit = restored
    precondition((try? restored.edit(oldItem, title: restored.ordered[1].title, question: "duplicate")) == nil)
    precondition((try? restored.edit(oldItem, title: "Empty", question: "  ")) == nil)
    precondition(restored.items == beforeEdit.items)
    try restored.edit(oldItem, title: "Week planning", question: "Which metrics matter?")
    let changed = try QuestionLibrary(profile: folder)
    precondition(changed.items.count == QuestionLibrary.limit && changed.ordered[0].isPinned)
    precondition(changed.ordered[0].title == "Week planning" && changed.ordered[0].question == "Which metrics matter?")
    try restored.edit(changed.ordered[0], title: "WEEK PLANNING", question: "Updated")
    precondition(restored.ordered[0].question == "Updated" && restored.ordered[0].isPinned)
    var stale = beforeEdit
    precondition((try? stale.edit(oldItem, title: "Bad", question: "Overwrites a new edit")) == nil)
    let verifiedEdits = try QuestionLibrary(profile: folder)
    precondition(verifiedEdits.items == restored.items)
    print("Shortcut editing preserved pin and order at capacity, rejected duplicate names and stale writes.")
    try restored.remove(restored.ordered[0])
    precondition(restored.pinCount == 3)
    // Simulate a malformed profile and an earlier profile without pin metadata.
    let invalidPins = (0..<5).map { SavedQuestion(title: "Test \($0)", question: "test", pinned: true) }
    try JSONEncoder().encode(invalidPins).write(to: saved)
    precondition((try? QuestionLibrary(profile: folder)) == nil)
    try Data(#"[{"question":"Sample","title":"Legacy"}]"#.utf8).write(to: saved)
    let legacy = try QuestionLibrary(profile: folder)
    precondition(legacy.ordered.first?.question == "Sample" && legacy.pinCount == 0)
    print("Question pins passed old-file compatibility, profile isolation, ordering, limits and removal.")
    try Data("invalid".utf8).write(to: saved)
    precondition((try? QuestionLibrary(profile: folder)) == nil)
    try files.createSymbolicLink(at: other.appendingPathComponent("questions.json"), withDestinationURL: saved)
    precondition((try? QuestionLibrary(profile: other)) == nil)
    umask(oldMask)
    print("Question shortcuts passed private permissions, round trip, duplicate, limit, stale write and profile checks.")
    try nodeChecks(folder)
    let fake = folder.appendingPathComponent("stub")
    func install(_ command: String) throws {
      try ("#!/bin/sh\n" + command + "\n").write(to: fake, atomically: true, encoding: .utf8)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    }
    for target in AskProvider.cliProviders {
      let flags = target.arguments
      precondition(!flags.contains(question))
      if target == .codex {
        precondition(flags.first == "exec" && flags.last == "-")
        for name in [
          "--ephemeral", "--ignore-user-config", "read-only", "shell_tool", "hooks",
          "apps", "computer_use", "web_search=\"disabled\"", "plugins", "multi_agent",
        ] {
          precondition(flags.contains(name))
        }
      } else {
        precondition(flags.contains("--safe-mode") && flags.contains("--restricted"))
        precondition(flags.contains("--no-session-persistence"))
        precondition(flags.contains("--strict-mcp-config"))
        precondition(flags[flags.firstIndex(of: "--tools")! + 1] == "")
      }
      try install(
        #"""
        case "$PWD" in */OpsAsk-*) ;; *) exit 1;; esac
        [ -z "$(ls -A)" ] || exit 2
        case "$*" in *Question*) exit 3;; esac
        cat
        """#)
      let result = try AskRequest.run(target, executable: fake, text: payload, timeout: 2)
      precondition(result == payload)
    }
    try install("echo 'untrusted error'; exit 2")
    do {
      _ = try AskRequest.run(.codex, executable: fake, text: question, timeout: 2)
      fatalError("Nonzero exit not rejected")
    } catch QuotaProcess.Failure.io {}
    do {
      _ = try AskRequest.run(.claude, executable: fake, text: String(repeating: "x", count: 8193))
      fatalError("Oversized input not rejected")
    } catch QuotaProcess.Failure.tooLarge {}
    try install("exec /bin/sleep 10")
    let start = Date()
    do {
      _ = try AskRequest.run(.codex, executable: fake, text: question, timeout: 0.2)
      fatalError("Expected timeout")
    } catch QuotaProcess.Failure.timeout {}
    precondition(Date().timeIntervalSince(start) < 2)
    try await cancellationChecks(folder)
    print(
      "Ask preview, numeric opt-in, CLI arguments, stdin, empty directory, errors and timeout checks passed"
    )
  }
}
