import Darwin
import Foundation

enum StorageProfile {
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
private let storageRoot: URL = {
  let files = FileManager.default
  #if OPS_TEST
    return files.temporaryDirectory.appendingPathComponent(
      "ops-check-\(UUID().uuidString)", isDirectory: true)
  #else
    return files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Ops Local", isDirectory: true)
  #endif
}()

let liveState: URL = profileName.map {
  storageRoot.appendingPathComponent("Profiles", isDirectory: true)
    .appendingPathComponent($0, isDirectory: true)
} ?? storageRoot

private func prepareDirectory(_ directory: URL, preservingPermissions: Bool = false) throws {
  let files = FileManager.default
  try files.createDirectory(
    at: directory, withIntermediateDirectories: true,
    attributes: [.posixPermissions: 0o700])
  let props = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
  guard props.isSymbolicLink != true && props.isDirectory == true else {
    throw CocoaError(.fileWriteNoPermission)
  }
  if preservingPermissions {
    let attributes = try files.attributesOfItem(atPath: directory.path)
    guard let mode = attributes[.posixPermissions] as? NSNumber,
      mode.intValue & 0o077 == 0
    else { throw CocoaError(.fileWriteNoPermission) }
  } else {
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
  }
}

func prepareStorage() throws {
  if profileName != nil {
    try prepareDirectory(storageRoot, preservingPermissions: true)
    try prepareDirectory(liveState.deletingLastPathComponent(), preservingPermissions: true)
  }
  try prepareDirectory(liveState)
}

func holdProfileLock(in profile: URL) throws -> FileHandle {
  let path = profile.appendingPathComponent("profile.lock").path
  let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
  guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
  var info = stat()
  guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
    info.st_uid == geteuid(), info.st_mode & 0o077 == 0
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
