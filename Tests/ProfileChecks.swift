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
    print("Validated profile arguments and independent Quick Start state")
  }
}
