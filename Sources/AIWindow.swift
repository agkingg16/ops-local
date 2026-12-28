import AppKit
import SwiftUI

enum AskProvider: String, CaseIterable, Sendable {
  case codex = "Codex"
  case claude = "Claude Code"

  case local = "Local model"

  var tool: LocalTool? {
    switch self {
    case .codex: return .codex
    case .claude: return .claude
    case .local: return nil
    }
  }

  static var cliProviders: [Self] { allCases.filter { $0.tool != nil } }

  // Fixed arguments only. Never put prompt text, paths to attachments or
  // session IDs into the command line. Unsupported flags fail closed.
  var arguments: [String] {
    switch self {
    case .codex:
      let disabled = [
        "shell_tool", "unified_exec", "shell_snapshot", "hooks", "apps", "plugins",
        "computer_use", "browser_use", "in_app_browser", "multi_agent", "memories",
        "image_generation",
      ]
      return [
        "exec", "--ephemeral", "--ignore-user-config", "--skip-git-repo-check",
        "--sandbox", "read-only", "--color", "never", "-c", "approval_policy=\"never\"",
        "-c", "web_search=\"disabled\"", "-c", "project_doc_max_bytes=0",
        "-c", "skills.include_instructions=false", "-c", "memories.generate_memories=false",
      ]
        + disabled.flatMap { ["--disable", $0] } + ["-"]
    case .local: return []
    case .claude:
      return [
        "--print", "--safe-mode", "--restricted", "--no-session-persistence",
        "--strict-mcp-config", "--disallowedTools", "mcp__*", "--disable-slash-commands",
        "--no-chrome", "--tools", "",
        "--permission-prompts", "none", "--output-format", "text",
      ]
    }
  }
}

struct AskReading {
  let at: Date
  let text: String
  func current(at now: Date) -> Bool { (0..<30).contains(now.timeIntervalSince(at)) }
}

enum AskRequest {
  static let maxBytes = 8192

  private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
      if lock.withLock({ cancelled }) { throw CancellationError() }
    }
  }

  static func snapshot(cpu: Double?, ram: Double?) -> String? {
    guard let cpu, let ram, (0...100).contains(cpu), ram.isFinite, ram >= 0 else { return nil }
    return String(
      format: "CPU usage: %.1f%%\nRAM in use: %.2f GiB",
      locale: Locale(identifier: "en_US_POSIX"), cpu, ram)
  }

  static func payload(_ question: String, snapshot: String?) -> String {
    let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return "" }
    return text + (snapshot.map { "\n\n" + $0 } ?? "")
  }

  static func run(
    _ provider: AskProvider, executable: URL, text: String,
    timeout: TimeInterval = 90, explicitSelection: Bool = false,
    checkCancellation: @escaping () throws -> Void = {}
  ) throws -> String {
    guard !text.isEmpty, text.utf8.count <= maxBytes else { throw QuotaProcess.Failure.tooLarge }
    guard provider.tool != nil else { throw QuotaProcess.Failure.io }
    let child = try QuotaProcess(
      executable, provider.arguments, timeout: timeout, explicitSelection: explicitSelection,
      checkCancellation: checkCancellation)
    defer { child.stop() }
    try child.submit(Data(text.utf8))
    var output = Data()
    while let chunk = try child.next() { output.append(chunk) }
    try child.requireSuccess()
    guard
      let reply = String(data: output, encoding: .utf8)?.trimmingCharacters(
        in: .whitespacesAndNewlines),
      !reply.isEmpty
    else { throw QuotaProcess.Failure.io }
    return reply
  }

  static func runCLI(
    _ provider: AskProvider, executable: URL, text: String,
    timeout: TimeInterval = 90, explicitSelection: Bool = false
  ) async throws -> String {
    let cancellation = Cancellation()
    let result: Result<String, Error> = await withTaskCancellationHandler {
      if Task.isCancelled { return .failure(CancellationError()) }
      return await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(returning: Result {
            try run(provider, executable: executable, text: text, timeout: timeout,
                    explicitSelection: explicitSelection, checkCancellation: cancellation.check)
          })
        }
      }
    } onCancel: {
      cancellation.cancel()
    }
    try Task.checkCancellation()
    return try result.get()
  }
}

@MainActor
enum AIWindow {
  private static var window: NSWindow?
  private static var sample: (cpu: Double?, ram: Double?, at: Date)?
  static func update(cpu: Double?, ram: Double?, measuredAt: Double) {
    sample = (cpu, ram, Date(timeIntervalSince1970: measuredAt))
  }
  static var snapshot: AskReading? {
    guard let sample, (0..<30).contains(Date.now.timeIntervalSince(sample.at)),
      let text = AskRequest.snapshot(cpu: sample.cpu, ram: sample.ram) else { return nil }
    return AskReading(at: sample.at, text: text)
  }

  static func show() {
    if window == nil {
      let panel = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 630, height: 740),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false)
      panel.title = "Ask AI · Ops Local"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      panel.minSize = NSSize(width: 520, height: 660)
      panel.center()
      window = panel
    }
    guard let window else { return }
    if !window.isVisible { window.contentView = NSHostingView(rootView: AskView()) }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  static func isAskWindow(_ candidate: Any?) -> Bool {
    (candidate as? NSWindow) === window && window != nil
  }

  static func showSetup() {
    let alert = NSAlert()
    alert.messageText = "Connect the Claude Code status line"
    let guide = Bundle.main.url(forResource: "CLAUDE_CODE", withExtension: "md")
    let executable = Bundle.main.executableURL
      ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    guard let command = StorageProfile.statusLineCommand(executable: executable, profile: profileName)
    else {
      alert.messageText = "Move Ops Local to Applications first"
      alert.informativeText =
        "This copy is running from a temporary location. Quit Ops Local, move the app to Applications, then reopen it and copy the status line setting."
      alert.addButton(withTitle: "OK")
      alert.runModal()
      return
    }
    let setting = ["statusLine": ["type": "command", "command": command]]
    guard let data = try? JSONSerialization.data(withJSONObject: setting, options: [.prettyPrinted, .sortedKeys]),
      let text = String(data: data, encoding: .utf8)
    else { return }
    let destination = profileName.map { "the \($0) profile" } ?? "your default Ops Local profile"
    alert.informativeText =
      "Copy the setting for \(destination), then merge it into your Claude Code settings. If you move the app, copy the setting again. If you already have a status line, see the guide first."
    alert.addButton(withTitle: "Copy Setting")
    if guide != nil { alert.addButton(withTitle: "Open Guide") }
    alert.addButton(withTitle: "Cancel")
    switch alert.runModal() {
    case .alertFirstButtonReturn:
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
    case .alertSecondButtonReturn:
      if let guide { NSWorkspace.shared.open(guide) }
    default: break
    }
  }
}

private struct AskView: View {
  @ObservedObject private var connections = Connections.shared
  @State private var provider: AskProvider = .codex
  @State private var question = ""
  @State private var shortcuts = false
  @State private var snapshot: AskReading?
  @State private var answer = ""
  @State private var notice = ""
  @State private var request: Task<Void, Never>?
  @ObservedObject private var localUsage = LocalModelUsage.shared
  @State private var localReplyTokens: String?
  @State private var localPort = ""
  @State private var localModel = ""
  private var pending: Bool { request != nil }
  private var localChat: LocalChat? {
    guard let port = Int(localPort) else { return nil }
    return try? LocalChat(port: port, model: localModel)
  }
  private var text: String { AskRequest.payload(question, snapshot: snapshot?.text) }

  var body: some View {
    ZStack {
      if shortcuts {
        QuestionShortcuts(draft: AskRequest.payload(question, snapshot: nil), close: { shortcuts = false }) { selected in
          question = selected
          snapshot = nil
          answer = ""
          localReplyTokens = nil
          notice = ""
          shortcuts = false
        }
      } else {
        editor
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
      if AIWindow.isAskWindow(event.object) { clear() }
    }
    .onDisappear { clear() }
  }

  private var editor: some View {
    VStack(alignment: .leading, spacing: provider == .local ? 9 : 14) {
      HStack {
        Text("Ask AI").font(.largeTitle.bold())
        Spacer()
        Button("Shortcuts…") { shortcuts = true }.disabled(pending)
        Button("Claude Code setup…") { AIWindow.showSetup() }
      }
      Picker("Send with", selection: $provider) {
        ForEach(AskProvider.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented).disabled(pending)
      if let tool = provider.tool {
        HStack {
          Text("Command-line tool").font(.callout).foregroundStyle(.secondary)
          Spacer()
          ConnectionPicker(tool: tool).disabled(pending)
        }
        ConnectionWarning()
      } else {
        HStack {
          Text("127.0.0.1").font(.callout).monospaced()
          TextField("Port", text: $localPort).frame(width: 72)
          TextField("Model ID", text: $localModel)
        }
        .disabled(pending)
        VStack(alignment: .leading, spacing: 5) {
          if localChat == nil {
            Text("Enter your local server’s port and model ID.").foregroundStyle(.secondary)
          }
          Toggle("Count tokens until I quit Ops Local", isOn: Binding(
            get: { localUsage.enabled }, set: { localUsage.setEnabled($0) }))
            .help("Counts only new replies reporting both token counts. Turning this off clears totals. No prompts or model IDs are kept.")
          if let total = localUsage.totals(from: .distantPast, to: .distantFuture) {
            Text(total + " · Turn off to clear").monospacedDigit().foregroundStyle(.secondary)
          }
        }.font(.callout)
      }
      Text("What would you like to know?").font(.headline)
      TextEditor(text: $question).font(.body).autocorrectionDisabled().privacySensitive().padding(5)
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
        .frame(minHeight: 68, idealHeight: 84, maxHeight: 125)
        .accessibilityLabel("Question").disabled(pending)
      HStack {
        Toggle(
        "Include CPU and RAM",
        isOn: Binding(
          get: { snapshot != nil },
          set: { include in
            snapshot = include ? AIWindow.snapshot : nil
            notice = include && snapshot == nil ? "Waiting for a recent CPU and RAM sample." : ""
          }
        )
        ).disabled(pending)
        Spacer()
        if let snapshot {
          TimelineView(.periodic(from: .now, by: 1)) { _ in
            if snapshot.current(at: .now) {
              Text(snapshot.at, style: .time).font(.caption).foregroundStyle(.secondary)
            } else {
              Text("Reading expired").font(.caption).foregroundStyle(.orange)
            }
          }
          Button("Refresh reading") {
            if let next = AIWindow.snapshot {
              self.snapshot = next
              notice = ""
            } else { notice = "Waiting for a recent CPU and RAM sample." }
          }.disabled(pending)
        }
      }
      HStack {
        Text("Message preview").font(.headline)
        Spacer()
        Text("\(text.utf8.count) / \(AskRequest.maxBytes) bytes").font(.caption)
          .foregroundStyle(text.utf8.count > AskRequest.maxBytes ? Color.orange : Color.secondary)
      }
      ScrollView {
        Text(verbatim: text.isEmpty ? "Your message will appear here." : text)
          .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
      }.padding(10).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
        .frame(minHeight: 70, idealHeight: 90, maxHeight: 150)
      Text(
        provider == .local
          ? "Send passes the preview to the server on this Mac. Use a server you trust with this message. The server may log it or forward it."
          : "Send shares this message with \(provider.rawValue) through its signed-in CLI. Your plan or API charges may apply. The CLI can add its own context. Ops Local attaches no files and saves no chat history."
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Copy for another AI") {
          guard validPreview() else { return }
          NSPasteboard.general.clearContents()
          notice =
            NSPasteboard.general.setString(text, forType: .string)
            ? "Copied. Paste into Gemini or another AI." : "Couldn’t copy the message."
        }.disabled(text.isEmpty)
        Spacer()
        if pending { ProgressView().controlSize(.small) }
        Button(provider == .local ? "Send to local model" : "Send to \(provider.rawValue)") { send() }
          .buttonStyle(.borderedProminent)
          .disabled(pending || text.isEmpty || text.utf8.count > AskRequest.maxBytes
                    || (provider == .local && localChat == nil))
      }
      if !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(.secondary) }
      Divider()
      HStack {
        Text("Answer").font(.headline)
        Spacer()
        if let localReplyTokens {
          Text("Local model · " + localReplyTokens).font(.callout).monospacedDigit()
            .foregroundStyle(.secondary).textSelection(.enabled)
        }
      }
      ScrollView {
        Text(
          verbatim: answer.isEmpty
            ? (pending ? "Waiting for \(provider.rawValue)…" : "Each request starts fresh.")
            : answer
        )
        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
      }.frame(maxWidth: .infinity, minHeight: 60, maxHeight: .infinity)
    }
    .padding(22)
  }

  private func clear() {
    shortcuts = false
    request?.cancel()
    request = nil
    question = ""
    snapshot = nil
    answer = ""
    localReplyTokens = nil
    notice = ""
    localPort = ""
    localModel = ""
  }

  private func validPreview() -> Bool {
    if let snapshot, !snapshot.current(at: .now) {
      notice = "Refresh or remove the expired reading, then review the preview."
      return false
    }
    return true
  }

  private func send() {
    guard !pending, validPreview() else { return }
    let target = provider
    let payload = text
    let session = localUsage.session
    let perform: @Sendable () async throws -> LocalChat.Reply
    if target == .local {
      guard let chat = localChat else { return }
      perform = { try await chat.sendWithUsage(payload) }
    } else {
      guard let tool = target.tool, let command = connections.executable(tool) else {
        notice = "Choose a working \(target.rawValue) installation and sign in, or copy the message."
        return
      }
      let selected = connections.selection(tool) != nil
      perform = {
        let response = try await AskRequest.runCLI(target, executable: command, text: payload, explicitSelection: selected)
        return LocalChat.Reply(text: response, tokens: nil)
      }
    }
    answer = ""
    localReplyTokens = nil
    notice = ""
    request = Task {
      defer { if !Task.isCancelled { request = nil } }
      do {
        try Task.checkCancellation()
        let reply = try await perform()
        guard !Task.isCancelled else { return }
        answer = reply.text
        if target == .local {
          localReplyTokens = LocalChat.Tokens.label(reply.tokens)
          localUsage.record(reply.tokens, session: session)
        }
      } catch {
        guard !Task.isCancelled else { return }
        switch error {
        case let local as LocalChat.Failure:
          notice = local.localizedDescription
        case QuotaProcess.Failure.timeout:
          notice = "The request timed out. Check the CLI before sending again."
        default:
          notice = "No answer. Check your \(target.rawValue) settings."
        }
      }
    }
  }
}
