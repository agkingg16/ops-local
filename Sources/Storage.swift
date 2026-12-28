import Darwin
import Foundation

enum StorageProfile {
  // Picker children must reopen the same support root AND selected folder.
  // Compare a generated value only. Never use environment input as a path.
  static let handoffKey = "OPS_LOCAL_PROFILE_IDENTITY"
  static func handoff(root: stat, target: stat) -> String {
    "\(root.st_dev):\(root.st_ino):\(target.st_dev):\(target.st_ino)"
  }

  static func name(arguments: [String]) throws -> String? {
    guard arguments.contains(where: { $0 == "--profile" || $0.hasPrefix("--profile=") }) else {
      return nil
    }
    let hasProfile = arguments.count == 2
      || (arguments.count == 3 && arguments[2] == "--claude-statusline")
    guard hasProfile, arguments[0] == "--profile",
      let first = arguments[1].utf8.first, asciiAlphanumeric(first),
      arguments[1].utf8.count <= 32,
      arguments[1].utf8.allSatisfy({ asciiAlphanumeric($0) || $0 == 45 || $0 == 95 })
    else { throw CocoaError(.fileWriteInvalidFileName) }
    return arguments[1].lowercased()
  }

  static func statusLineCommand(executable: URL, profile: String?) -> String? {
    // A copied command outlives this process, including a macOS translocation.
    let path = executable.standardizedFileURL.path
    guard executable.isFileURL,
      !path.hasPrefix("/tmp/"), !path.hasPrefix("/private/tmp/"),
      !path.hasPrefix("/var/folders/"), !path.hasPrefix("/private/var/folders/"),
      !path.contains("/AppTranslocation/"), !path.contains("/.build/package.")
    else { return nil }
    func shellQuote(_ value: String) -> String {
      "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    let profileArgument = profile.map { " --profile " + shellQuote($0) } ?? ""
    return shellQuote(executable.path) + profileArgument + " --claude-statusline"
  }

  private static func asciiAlphanumeric(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
  }
}

let profileName = try? StorageProfile.name(arguments: Array(CommandLine.arguments.dropFirst()))

// Storage belongs to the current macOS user. Nothing is read from other
// installations. The test binary uses an isolated temporary directory.
// A cached pathname could silently switch profiles after a rename. Keep the
// directory descriptor open and give URL clients a verified Darwin object-ID
// path that continues to name that directory across renames.
struct PinnedProfile {
  let root: URL
  let directory: URL
  let handoff: String
  private let handles: [FileHandle]

  private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
  private struct UnsupportedVolume: LocalizedError {
    var errorDescription: String? {
      "This volume cannot keep the profile tied to its original folder. Ops Local needs storage that supports persistent file IDs."
    }
  }

  private struct SelectionChanged: LocalizedError {
    var errorDescription: String? {
      "The selected profile folder changed. Refresh the profile list and choose it again."
    }
  }

  init(root location: URL, name: String?, createSupport: Bool = false, expected: String? = nil) throws {
    if let name, (try? StorageProfile.name(arguments: ["--profile", name])) != name {
      throw CocoaError(.fileWriteInvalidFileName)
    }
    guard location.isFileURL else { throw CocoaError(.fileWriteInvalidFileName) }
    let base = open(location.deletingLastPathComponent().path, Self.flags)
    guard base >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    defer { close(base) }
    var parent = base
    var opened = [FileHandle]()
    var pinned = [URL]()
    if createSupport {
      for component in ["Library", "Application Support"] {
        guard expected != nil || mkdirat(parent, component, 0o700) == 0 || errno == EEXIST
        else { throw CocoaError(.fileWriteNoPermission) }
        let fd = openat(parent, component, Self.flags)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        opened.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else { throw CocoaError(.fileWriteNoPermission) }
        parent = fd
      }
    }
    let parts = [location.lastPathComponent] + (name.map { ["Profiles", $0] } ?? [])
    var rootInfo = stat(), targetInfo = stat()
    for (index, component) in parts.enumerated() {
      guard !component.isEmpty, component != ".", component != "..", !component.contains("/"),
        expected != nil || mkdirat(parent, component, 0o700) == 0 || errno == EEXIST
      else { throw CocoaError(.fileWriteNoPermission) }
      let fd = openat(parent, component, Self.flags)
      guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
      opened.append(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
        info.st_flags & UInt32(SF_DATALESS) == 0 else { throw CocoaError(.fileWriteNoPermission) }
      if index == 0 { rootInfo = info }
      targetInfo = info
      // Handoffs are strictly open-only. Never repair a changed mode,
      // create a missing profile or modify a replacement before checking it.
      if expected == nil && index == parts.count - 1 {
        guard fchmod(fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
      } else if info.st_mode & 0o077 != 0 {
        throw CocoaError(.fileWriteNoPermission)
      }
      let path = "/.vol/\(info.st_dev)/\(info.st_ino)"
      let check = open(path, Self.flags)
      guard check >= 0 else { throw UnsupportedVolume() }
      defer { close(check) }
      var identity = stat()
      guard fstat(check, &identity) == 0, identity.st_dev == info.st_dev,
        identity.st_ino == info.st_ino else { throw UnsupportedVolume() }
      pinned.append(URL(fileURLWithPath: path, isDirectory: true))
      parent = fd
    }
    handoff = StorageProfile.handoff(root: rootInfo, target: targetInfo)
    if let expected, handoff != expected { throw SelectionChanged() }
    handles = opened
    root = pinned[0]
    directory = pinned[parts.count - 1]
  }
}

private let activeStorage = Result {
  let name = try StorageProfile.name(arguments: Array(CommandLine.arguments.dropFirst()))
  #if OPS_TEST
    let trusted = FileManager.default.temporaryDirectory
    let folder = "ops-check-" + UUID().uuidString
    let support = false
  #else
    let trusted = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .deletingLastPathComponent().deletingLastPathComponent()
    let folder = "Ops Local"
    let support = true
  #endif
  guard let physical = realpath(trusted.path, nil) else { throw CocoaError(.fileWriteNoPermission) }
  defer { free(physical) }
  let base = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
  return try PinnedProfile(root: base.appendingPathComponent(folder, isDirectory: true),
    name: name, createSupport: support,
    expected: ProcessInfo.processInfo.environment[StorageProfile.handoffKey])
}

// Some models initialize before main's throwing startup check. A non-directory
// parent makes those accesses fail closed if preparing the profile failed.
private let unavailableStorage = URL(fileURLWithPath: "/dev/null/unavailable", isDirectory: true)
let liveState = (try? activeStorage.get().directory) ?? unavailableStorage
let profilePickerRoot = (try? activeStorage.get().root) ?? unavailableStorage

func prepareStorage() throws {
  _ = try activeStorage.get()
}

func holdProfileLock(in profile: URL) throws -> FileHandle {
  let path = profile.appendingPathComponent("profile.lock").path
  let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
  guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
    info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
  else {
    close(fd)
    throw CocoaError(.fileWriteNoPermission)
  }
  guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
    let failure = POSIXErrorCode(rawValue: errno) ?? .EIO
    close(fd)
    throw POSIXError(failure)
  }
  return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

enum Onboarding {
  static let completed = "setupGuideCompleted"

  // Earlier releases recorded "welcomed" before the window even appeared.
  // Only an explicit Done action completes setup for this profile.
  static func needsQuickStart(profile: URL? = profileName == nil ? nil : liveState) -> Bool {
    !value(completed, profile: profile)
  }

  static func value(_ key: String, profile: URL? = profileName == nil ? nil : liveState) -> Bool {
    if let profile {
      return settings(in: profile)[key] ?? false
    }
    return UserDefaults.standard.bool(forKey: key)
  }

  static func set(_ value: Bool, for key: String, profile: URL? = profileName == nil ? nil : liveState) throws {
    if let profile {
      let url = profile.appendingPathComponent("onboarding.json")
      var updated = settings(in: profile)
      updated[key] = value
      try JSONEncoder().encode(updated).write(to: url, options: .atomic)
    } else {
      UserDefaults.standard.set(value, forKey: key)
    }
  }

  private static func settings(in profile: URL) -> [String: Bool] {
    let url = profile.appendingPathComponent("onboarding.json")
    guard (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]))
      .map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true,
      let data = try? Data(contentsOf: url),
      let values = try? JSONDecoder().decode([String: Bool].self, from: data)
    else { return [:] }
    return values
  }
}
