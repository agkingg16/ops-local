import AppKit
import Darwin
import SwiftUI

enum LocalTool: String, CaseIterable {
  case codex, claude, agy

  var name: String {
    switch self {
    case .codex: return "Codex"
    case .claude: return "Claude Code"
    case .agy: return "Gemini via Antigravity"
    }
  }

  func accepts(_ file: URL) -> Bool {
    file.isFileURL
      && (file.lastPathComponent == rawValue
        || (self == .codex && file.pathExtension.lowercased() == "app"))
  }

  func executable(_ explicit: URL?) -> URL? {
    if let explicit, !accepts(explicit) { return nil }
    switch self {
    case .codex: return CodexConnector.detect(executable: explicit)
    case .agy: return GeminiStatus.detect(executable: explicit)
    case .claude:
      let files = FileManager.default
      let choices =
        explicit.map { [$0] } ?? [
          files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude"),
          URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
          URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
      return choices.first {
        files.isExecutableFile(atPath: $0.path)
          && (try? $0.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            .isRegularFile) == true
      }
    }
  }
}

// Store only the explicit local selections. Do not restore CLI output, prompts or account data.
@MainActor final class Connections: ObservableObject {
  static let shared = Connections()
  private let file = liveState.appendingPathComponent("tools.json")
  @Published private(set) var paths: [String: String] = [:]
  @Published private(set) var unreadable = false
  @Published private(set) var notice: String?

  init() {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      unreadable = errno != ENOENT
      return
    }
    defer { close(fd) }
    var info = stat()
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
      info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
      (1...16384).contains(info.st_size),
      let data = try? handle.read(upToCount: 16384),
      let saved = try? JSONDecoder().decode([String: String].self, from: data),
      saved.allSatisfy({ key, path in
        path.hasPrefix("/") && !path.utf8.contains(0)
          && LocalTool(rawValue: key)?.accepts(URL(fileURLWithPath: path)) == true
      })
    else {
      unreadable = true
      return
    }
    paths = saved
  }

  func selection(_ tool: LocalTool) -> URL? {
    paths[tool.rawValue].map { URL(fileURLWithPath: $0) }
  }

  func executable(_ tool: LocalTool) -> URL? {
    unreadable ? nil : tool.executable(selection(tool))
  }

  func select(_ tool: LocalTool, file: URL?) {
    guard !unreadable else { return }
    if let file, tool.executable(file) == nil {
      notice =
        "Choose an executable named \(tool.rawValue)" + (tool == .codex ? " or a Codex app." : ".")
      return
    }
    var next = paths
    next[tool.rawValue] = file?.path
    persist(next)
  }

  func reset() { persist([:]) }

  private func persist(_ next: [String: String]) {
    do {
      try prepareStorage()
      let data = try JSONEncoder().encode(next)
      guard data.count <= 16384 else { throw CocoaError(.fileWriteOutOfSpace) }
      try data.write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      unreadable = false
      paths = next
      notice = nil
    } catch {
      notice = "Couldn’t save the selection. Check access to your local application support folder."
    }
  }

  func choose(_ tool: LocalTool) {
    let picker = NSOpenPanel()
    picker.message =
      "Choose a trusted \(tool.name) installation. A Node script can run the node binary beside it. Only choose tools and runtimes you trust."
    picker.canChooseDirectories = false
    picker.allowsMultipleSelection = false
    picker.resolvesAliases = false
    if picker.runModal() == .OK, let file = picker.url { select(tool, file: file) }
  }
}

struct ConnectionPicker: View {
  @ObservedObject private var connections = Connections.shared
  let tool: LocalTool
  var body: some View {
    let selection = connections.selection(tool)
    HStack {
      if connections.unreadable {
        Button("Reset CLI choices") { connections.reset() }
          .help("Clear all tool selections and use automatic discovery")
      } else {
        Button(selection?.lastPathComponent ?? "Choose \(tool.rawValue)…") {
          connections.choose(tool)
        }
        .help(selection?.path ?? "Choose a trusted installation for this Mac")
        .accessibilityLabel("Choose the \(tool.name) installation")
        .lineLimit(1)
        if selection != nil {
          Button("Use automatic") { connections.select(tool, file: nil) }
            .help("Forget the saved path for \(tool.name)")
        }
      }
    }
  }
}

struct ConnectionWarning: View {
  @ObservedObject private var connections = Connections.shared
  var body: some View {
    if let error = connections.unreadable
      ? "Saved CLI choices are unreadable. Reset them before connecting." : connections.notice
    {
      Label(error, systemImage: "exclamationmark.triangle")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
}
