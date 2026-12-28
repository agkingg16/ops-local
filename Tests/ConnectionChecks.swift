import Darwin
import Foundation

@main
enum ConnectionChecks {
  @MainActor static func main() throws {
    #if OPS_TEST
      umask(0o077)
      try prepareStorage()
      defer { try? FileManager.default.removeItem(at: liveState) }
      let file = liveState.appendingPathComponent("tools.json")
      let fs = FileManager.default
      let chosen = Connections()
      precondition(chosen.paths.isEmpty && !chosen.unreadable)
      for tool in LocalTool.allCases {
        let stub = liveState.appendingPathComponent(tool.rawValue)
        try Data("#!/bin/sh\nexit 99\n".utf8).write(to: stub)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        chosen.select(tool, file: stub)
        precondition(chosen.selection(tool)?.path == stub.path)
        let restored = Connections()
        precondition(restored.executable(tool)?.path == stub.path)
        try fs.removeItem(at: stub)
        precondition(restored.executable(tool) == nil, "Never silently switch a missing choice")
      }
      let attrs = try fs.attributesOfItem(atPath: file.path)
      precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
      let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
      precondition(saved == chosen.paths && Set(saved.keys) == Set(["claude", "codex", "agy"]))
      chosen.select(.codex, file: liveState)
      precondition(chosen.notice != nil && chosen.paths == saved)
      chosen.select(.codex, file: nil)
      precondition(Connections().selection(.codex) == nil)
      try Data("{\"codex\":\"relative/codex\"}".utf8).write(to: file)
      let bad = Connections()
      precondition(bad.unreadable && bad.executable(.codex) == nil)
      bad.reset()
      precondition(!bad.unreadable && Connections().paths.isEmpty)
      try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
      precondition(Connections().unreadable)
      try fs.removeItem(at: file)
      let target = liveState.appendingPathComponent("dummy")
      try Data("{}".utf8).write(to: target)
      try fs.createSymbolicLink(at: file, withDestinationURL: target)
      precondition(Connections().unreadable)
      print("Explicit local tools, stale paths, permissions, malformed choices and reset passed")
    #endif
  }
}
