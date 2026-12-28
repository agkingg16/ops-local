import Foundation

@main
struct ProfileChecks {
  static func main() throws {
    let standard = try StorageProfile.name(arguments: [])
    precondition(standard == nil)
    let named = try StorageProfile.name(arguments: ["--profile", "Local_Rehearsal-1"])
    precondition(named == "local_rehearsal-1")
    let capture = try StorageProfile.name(arguments: ["--profile", "Local_Rehearsal-1", "--claude-statusline"])
    precondition(capture == named)
    for arguments in [
      ["--profile"], ["--profile="], ["--profile", "../anything"],
      ["--profile", "_private"], ["--profile", "profile name"],
      ["--profile", String(repeating: "x", count: 33)], ["--profile", "local", "--check-install"],
      ["--claude-statusline", "--profile", "local"], ["--profile", "local", "--claude-statusline", "extra"],
    ] {
      precondition((try? StorageProfile.name(arguments: arguments)) == nil)
    }
    let app = URL(fileURLWithPath: "/Applications/Example's Ops Local.app/Contents/MacOS/OpsLocal")
    precondition(StorageProfile.statusLineCommand(executable: app, profile: nil)
      == "'/Applications/Example'\\''s Ops Local.app/Contents/MacOS/OpsLocal' --claude-statusline")
    precondition(StorageProfile.statusLineCommand(executable: app, profile: capture)
      == "'/Applications/Example'\\''s Ops Local.app/Contents/MacOS/OpsLocal' --profile 'local_rehearsal-1' --claude-statusline")

    for parent in ["/private/var/folders/ab/cd/T/AppTranslocation/id/d", "/var/folders/x/y/T",
                   "/tmp", "/private/tmp", "/sandbox/.build/package.abc"] {
      let transient = URL(fileURLWithPath: parent + "/Ops Local.app/Contents/MacOS/OpsLocal")
      precondition(StorageProfile.statusLineCommand(executable: transient, profile: capture) == nil)
    }
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? files.removeItem(at: root) }
    let first = root.appendingPathComponent("one", isDirectory: true)
    let second = root.appendingPathComponent("two", isDirectory: true)
    for profile in [first, second] {
      try files.createDirectory(at: profile, withIntermediateDirectories: true)
    }
    precondition(Onboarding.needsQuickStart(profile: first))
    try Onboarding.set(true, for: "welcomed", profile: first)
    precondition(Onboarding.needsQuickStart(profile: first))
    try Onboarding.set(true, for: Onboarding.completed, profile: first)
    precondition(!Onboarding.needsQuickStart(profile: first))
    precondition(Onboarding.needsQuickStart(profile: second))
    try Onboarding.set(false, for: Onboarding.completed, profile: first)
    precondition(Onboarding.needsQuickStart(profile: first))
    precondition(!files.fileExists(atPath: second.appendingPathComponent("onboarding.json").path))
    let lock = try holdProfileLock(in: first)
    precondition((try? holdProfileLock(in: first)) == nil)
    let independent = try holdProfileLock(in: second)
    try independent.close()
    try lock.close()
    let reopened = try holdProfileLock(in: first)
    try reopened.close()
    #if OPS_TEST
      try prepareStorage()
      defer { try? files.removeItem(at: profilePickerRoot) }
      guard let physical = realpath(root.path, nil) else { preconditionFailure("Missing test root") }
      defer { free(physical) }
      let base = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
      _ = try PinnedProfile(root: base.appendingPathComponent("Fresh"), name: "demo", createSupport: true)
      precondition(files.fileExists(atPath: base.appendingPathComponent("Library/Application Support/Fresh/Profiles/demo").path))
      let storage = base.appendingPathComponent("Root")
      let namedStorage = try PinnedProfile(root: storage, name: "reader")
      let defaultID = try PinnedProfile(root: storage, name: nil).handoff
      let selectedID = namedStorage.handoff
      let accepted = try PinnedProfile(root: storage, name: "reader", expected: selectedID)
      precondition(accepted.directory == namedStorage.directory)
      precondition((try? PinnedProfile(root: storage, name: nil, expected: selectedID)) == nil)
      precondition((try? PinnedProfile(root: storage, name: "reader", expected: "")) == nil)
      let cached = namedStorage.directory.appendingPathComponent("settings.json")
      let original = storage.appendingPathComponent("Profiles/reader")
      let moved = base.appendingPathComponent("Moved")
      let other = base.appendingPathComponent("Other")
      try files.createDirectory(at: other, withIntermediateDirectories: false)
      let marker = other.appendingPathComponent("settings.json")
      try Data("other".utf8).write(to: marker)
      try Data("original".utf8).write(to: cached, options: .atomic)
      try files.moveItem(at: original, to: moved)
      precondition((try? PinnedProfile(root: storage, name: "reader", expected: selectedID)) == nil)
      precondition(!files.fileExists(atPath: original.path))
      let replacement = try PinnedProfile(root: storage, name: "reader")
      precondition((try? PinnedProfile(root: storage, name: "reader", expected: selectedID)) == nil)
      try files.moveItem(at: original, to: base.appendingPathComponent("Replacement"))
      try files.createSymbolicLink(at: original, withDestinationURL: other)
      let retained = try Data(contentsOf: cached)
      precondition(retained == Data("original".utf8))
      precondition((try? PinnedProfile(root: storage, name: "reader")) == nil)
      try files.moveItem(at: storage, to: base.appendingPathComponent("OldRoot"))
      // Root changed between picker validation and child startup. Even
      // moving the exact named folder into the new tree must be rejected.
      precondition((try? PinnedProfile(root: storage, name: nil, expected: defaultID)) == nil)
      precondition(!files.fileExists(atPath: storage.path))
      let newRoot = try PinnedProfile(root: storage, name: nil)
      precondition(newRoot.handoff != defaultID)
      precondition((try? PinnedProfile(root: storage, name: nil, expected: defaultID)) == nil)
      try files.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      try files.moveItem(at: base.appendingPathComponent("Replacement"), to: original)
      precondition((try? PinnedProfile(root: storage, name: "reader", expected: replacement.handoff)) == nil)
      let confirmed = try PinnedProfile(root: storage, name: nil, expected: newRoot.handoff)
      precondition(confirmed.directory == newRoot.directory)
      try Data("updated".utf8).write(to: cached, options: .atomic)
      let updated = try Data(contentsOf: moved.appendingPathComponent("settings.json"))
      let unchanged = try Data(contentsOf: marker)
      precondition(updated == Data("updated".utf8) && unchanged == Data("other".utf8))
      let pinnedLock = try holdProfileLock(in: namedStorage.directory)
      precondition((try? holdProfileLock(in: moved)) == nil)
      try pinnedLock.close()
      precondition((try? PinnedProfile(root: storage, name: "../bad")) == nil)
      let defaultStorage = try PinnedProfile(root: storage, name: nil)
      try files.moveItem(at: storage, to: base.appendingPathComponent("DefaultMoved"))
      try files.createSymbolicLink(at: storage, withDestinationURL: other)
      try Data("default".utf8).write(to: defaultStorage.directory.appendingPathComponent("settings.json"))
      let after = try Data(contentsOf: marker)
      precondition(after == unchanged && (try? PinnedProfile(root: storage, name: nil)) == nil)
      print("Pinned default and named profile reads, writes and locks passed after replacement")
    #endif
    print("Validated profile arguments and independent Quick Start state")
  }
}
