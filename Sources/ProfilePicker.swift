import AppKit
import Darwin
import SwiftUI

private enum ProfileIssue: LocalizedError {
  case name, existing, unsafe, busy, launch

  var errorDescription: String? {
    switch self {
    case .name: return "Use 1–32 letters (A–Z), digits, underscores or hyphens. Start with a letter or digit."
    case .existing: return "That name is taken. Select the existing profile or choose another name."
    case .unsafe: return "Can’t verify private profile storage. Check folder ownership, permissions and links."
    case .busy: return "That profile is already open. Use its menu bar icon, or quit that copy and try again."
    case .launch: return "Couldn’t start this copy of Ops Local. Check the app and refresh the profile list."
    }
  }
}

private struct ProfileDirectory {
  struct Entry: Identifiable {
    let name: String?
    let busy: Bool
    let handoff: String
    var id: String { name ?? "" }
    var label: String { name == "default" ? "default (named profile)" : name ?? "Default profile" }
    var arguments: [String] { name.map { ["--profile", $0] } ?? [] }
  }

  let root: URL
  private static let flags = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY

  static func canonical(_ raw: String) throws -> String {
    guard let name = try? StorageProfile.name(arguments: ["--profile", raw]) else { throw ProfileIssue.name }
    return name
  }

  // Keep parent directories open across validation and creation. A selected
  // name is always a single, canonical component, never a user-supplied path.
  private func directory<T>(_ parent: Int32, _ path: String, _ body: (Int32) throws -> T) throws -> T {
    let fd = openat(parent, path, Self.flags)
    guard fd >= 0 else { throw ProfileIssue.unsafe }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
      info.st_flags & UInt32(SF_DATALESS) == 0 else { throw ProfileIssue.unsafe }
    return try body(fd)
  }

  // A probe never creates or writes a lock. The new app must still acquire
  // its own exclusive holdProfileLock, even after a successful preflight.
  private func inspect(_ fd: Int32, root base: Int32, name: String?) throws -> Entry {
    var rootInfo = stat(), targetInfo = stat()
    guard fstat(base, &rootInfo) == 0, fstat(fd, &targetInfo) == 0 else { throw ProfileIssue.unsafe }
    let handoff = StorageProfile.handoff(root: rootInfo, target: targetInfo)
    var info = stat()
    guard fstatat(fd, "profile.lock", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return Entry(name: name, busy: false, handoff: handoff) }
      throw ProfileIssue.unsafe
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
      info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw ProfileIssue.unsafe }
    let lock = openat(fd, "profile.lock", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard lock >= 0 else { throw ProfileIssue.unsafe }
    defer { close(lock) }
    var current = stat()
    guard fstat(lock, &current) == 0, current.st_ino == info.st_ino, current.st_dev == info.st_dev,
      current.st_nlink == 1, current.st_uid == geteuid(), current.st_mode & 0o077 == 0
    else { throw ProfileIssue.unsafe }
    if flock(lock, LOCK_EX | LOCK_NB) == 0 { return Entry(name: name, busy: false, handoff: handoff) }
    guard errno == EWOULDBLOCK else { throw ProfileIssue.unsafe }
    return Entry(name: name, busy: true, handoff: handoff)
  }

  func list() throws -> (entries: [Entry], partial: Bool) {
    try directory(AT_FDCWD, root.path) { base in
      var entries = [try inspect(base, root: base, name: nil)]
      var info = stat()
      if fstatat(base, "Profiles", &info, AT_SYMLINK_NOFOLLOW) != 0 {
        guard errno == ENOENT else { throw ProfileIssue.unsafe }
        return (entries, false)
      }
      return try directory(base, "Profiles") { parent in
        let copy = dup(parent)
        guard copy >= 0 else { throw ProfileIssue.unsafe }
        guard let stream = fdopendir(copy) else { close(copy); throw ProfileIssue.unsafe }
        defer { closedir(stream) }
        var partial = false
        for index in 0...1024 {
          errno = 0
          guard let entry = readdir(stream) else {
            guard errno == 0 else { throw ProfileIssue.unsafe }
            break
          }
          if index == 1024 { partial = true; break }
          let length = Int(entry.pointee.d_namlen)
          let raw = withUnsafeBytes(of: entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
          }
          if raw?.hasPrefix(".") == true { continue }
          guard let raw, (try? Self.canonical(raw)) == raw,
            let safe = try? directory(parent, raw, { try inspect($0, root: base, name: raw) })
          else { partial = true; continue }
          entries.append(safe)
        }
        return (entries.sorted { $0.id < $1.id }, partial)
      }
    }
  }

  func prepare(name: String?, create: Bool) throws -> Entry {
    try directory(AT_FDCWD, root.path) { base in
      guard let name else {
        guard !create else { throw ProfileIssue.name }
        return try inspect(base, root: base, name: nil)
      }
      let id = try Self.canonical(name)
      if create, mkdirat(base, "Profiles", 0o700) != 0, errno != EEXIST { throw ProfileIssue.unsafe }
      return try directory(base, "Profiles") { parent in
        if create && mkdirat(parent, id, 0o700) != 0 {
          throw errno == EEXIST ? ProfileIssue.existing : ProfileIssue.unsafe
        }
        return try directory(parent, id) { try inspect($0, root: base, name: id) }
      }
    }
  }
}

@MainActor final class ProfilePicker: ObservableObject {
  private static let shared = ProfilePicker(
    root: profilePickerRoot,
    current: profileName)
  private let directory: ProfileDirectory
  fileprivate let current: String?
  private var window: NSWindow?
  private var children: [String: Process] = [:]
  @Published fileprivate var draft = ""
  @Published fileprivate private(set) var entries: [ProfileDirectory.Entry] = []
  @Published fileprivate private(set) var issue = ""
  @Published fileprivate private(set) var partial = false
  @Published fileprivate private(set) var opening: String?

  private init(root: URL, current: String?) {
    directory = ProfileDirectory(root: root)
    self.current = current
  }

  static func show() {
    let picker = shared
    if picker.window == nil {
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 535, height: 460),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
      window.title = "Profiles · Ops Local"
      window.isReleasedWhenClosed = false
      window.isRestorable = false
      let host = NSHostingView(rootView: ProfileList(picker: picker))
      host.sizingOptions = []
      window.contentView = host
      window.contentMinSize = NSSize(width: 495, height: 390)
      window.center()
      picker.window = window
    }
    picker.reload()
    NSApp.activate(ignoringOtherApps: true)
    picker.window?.makeKeyAndOrderFront(nil)
  }

  fileprivate func reload() {
    do {
      let result = try directory.list()
      entries = result.entries
      partial = result.partial
      issue = ""
    } catch {
      entries = []
      partial = false
      issue = error.localizedDescription
    }
  }

  fileprivate func select(_ name: String?, create: Bool = false) {
    guard opening == nil else { return }
    do {
      let target = try directory.prepare(name: name, create: create)
      if !create, let shown = entries.first(where: { $0.name == target.name }),
        shown.handoff != target.handoff { throw ProfileIssue.unsafe }
      if create { draft = "" }
      if target.name == current {
        window?.close()
        Dashboard.show(metric: .cpu, home: true)
        return
      }
      guard !target.busy else { throw ProfileIssue.busy }
      reload()
      #if !OPS_TEST
        try launch(target)
      #endif
    } catch {
      reload()
      issue = error.localizedDescription
    }
  }

  #if !OPS_TEST
    private func launch(_ target: ProfileDirectory.Entry) throws {
      guard children[target.id]?.isRunning != true else { throw ProfileIssue.busy }
      guard let executable = Bundle.main.executableURL, executable.isFileURL else { throw ProfileIssue.launch }
      let child = Process()
      child.executableURL = executable
      child.arguments = target.arguments
      var environment = ProcessInfo.processInfo.environment
      environment["OPS_LOCAL_OPEN_HOME"] = "1"
      environment[StorageProfile.handoffKey] = target.handoff
      child.environment = environment
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      child.terminationHandler = { [weak self] finished in
        Task { @MainActor in
          guard let self, self.children[target.id] === finished else { return }
          self.children[target.id] = nil
          if self.opening == target.id { self.opening = nil }
          self.reload()
          if finished.terminationStatus != 0 {
            self.issue = self.entries.contains(where: { $0.id == target.id && $0.handoff == target.handoff && $0.busy })
              ? ProfileIssue.busy.localizedDescription : ProfileIssue.launch.localizedDescription
          }
        }
      }
      do { try child.run() } catch { throw ProfileIssue.launch }
      children[target.id] = child
      opening = target.id
      Task { [weak self] in
        for _ in 0..<20 {
          try? await Task.sleep(for: .milliseconds(250))
          guard let self, self.children[target.id] === child, self.opening == target.id else { return }
          if let entry = try? self.directory.prepare(name: target.name, create: false),
            entry.handoff == target.handoff, entry.busy { break }
        }
        guard let self, self.children[target.id] === child, self.opening == target.id else { return }
        self.opening = nil
        self.reload()
        if !self.entries.contains(where: { $0.id == target.id && $0.handoff == target.handoff && $0.busy }) {
          self.issue = "Still waiting for confirmation. Refresh to check whether the profile opened."
        }
      }
    }
  #endif
}


private struct ProfileList: View {
  @ObservedObject var picker: ProfilePicker
  private var canonical: String? { try? ProfileDirectory.canonical(picker.draft) }
  private var existing: Bool { canonical.map { value in picker.entries.contains { $0.name == value } } ?? false }

  private func submit() {
    guard let canonical else { return }
    picker.select(canonical, create: !existing)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Profiles").font(.title.bold())
        Spacer()
        Button(action: picker.reload) { Label("Refresh", systemImage: "arrow.clockwise") }
          .keyboardShortcut("r").disabled(picker.opening != nil)
      }
      Text("Each profile opens in a separate copy of Ops Local with its own history and settings. Installed tools and sign-ins are shared on this Mac.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        TextField("Profile name", text: $picker.draft).onSubmit(submit)
        Button(existing ? "Open profile" : "Create & open", action: submit)
          .disabled(canonical == nil || picker.opening != nil)
      }
      Text(!picker.draft.isEmpty && canonical == nil ? ProfileIssue.name.localizedDescription :
        canonical.map { "Profile name · \($0)" } ?? "Names use up to 32 letters (A–Z), digits, hyphens or underscores.")
        .font(.callout).foregroundColor(!picker.draft.isEmpty && canonical == nil ? .orange : .secondary)
        .fixedSize(horizontal: false, vertical: true)
      if !picker.issue.isEmpty {
        Text(picker.issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if picker.partial {
        Text("Some items were skipped. Only private, accessible profiles are listed.")
          .font(.callout).foregroundStyle(.secondary)
      }
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(picker.entries) { item in
            HStack {
              Image(systemName: item.name == nil ? "house" : "person.crop.square")
                .foregroundStyle(.secondary).frame(width: 22)
              Text(item.label).lineLimit(1).truncationMode(.middle).help(item.label)
              Spacer()
              if item.name == picker.current {
                Text("Current").foregroundStyle(.secondary)
                Button("Home") { picker.select(item.name) }
              } else if picker.opening == item.id {
                Text("Opening…").foregroundStyle(.secondary)
              } else if item.busy {
                Text("Already open").foregroundStyle(.secondary)
                  .help("Use the menu bar icon for this profile.")
              } else {
                Button("Open") { picker.select(item.name) }
                  .accessibilityLabel("Open \(item.label)")
              }
            }.padding(.vertical, 9).padding(.horizontal, 12)
            Divider()
          }
        }
      }.background(.background, in: RoundedRectangle(cornerRadius: 9))
        .disabled(picker.opening != nil)
      Text("Only the default profile supports Open at Login. Closing this window leaves all profiles running.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.padding(20)
  }
}

#if OPS_TEST
extension ProfilePicker {
  static func test() {
    let fs = FileManager.default
    guard let resolved = realpath(fs.temporaryDirectory.path, nil) else { preconditionFailure("No test folder") }
    defer { free(resolved) }
    let root = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(UUID().uuidString)
    do {
      try fs.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? fs.removeItem(at: root) }
      let picker = ProfilePicker(root: root, current: nil)
      picker.reload()
      precondition(picker.issue.isEmpty && picker.entries.count == 1 && picker.entries.first?.arguments == [])
      let store = picker.directory
      let named = try store.prepare(name: "Studio-01_A", create: true)
      let opened = try PinnedProfile(root: root, name: named.name, expected: named.handoff)
      precondition(opened.handoff == named.handoff)
      precondition(named.arguments == ["--profile", "studio-01_a"] && !named.busy)
      precondition((try? store.prepare(name: "STUDIO-01_A", create: true)) == nil)
      for name in ["", "x y", ".hidden", "-option", "a/b", "a\nb", "ab\0", "../x",
                   "test;open", "x🙂", String(repeating: "a", count: 33)] {
        precondition((try? store.prepare(name: name, create: true)) == nil)
      }
      let profiles = root.appendingPathComponent("Profiles")
      let studio = profiles.appendingPathComponent("studio-01_a")
      let lock = try holdProfileLock(in: studio)
      let another = try store.prepare(name: "default", create: true)
      precondition(another.arguments == ["--profile", "default"])
      picker.select(named.name)
      precondition(picker.issue == ProfileIssue.busy.localizedDescription)
      precondition(picker.entries.count == 3 && picker.entries.last?.busy == true)
      try fs.createSymbolicLink(at: profiles.appendingPathComponent("alias"), withDestinationURL: studio)
      try fs.createDirectory(at: profiles.appendingPathComponent("shared"), withIntermediateDirectories: false)
      try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: profiles.appendingPathComponent("shared").path)
      let bad = profiles.appendingPathComponent("bad")
      try fs.createDirectory(at: bad, withIntermediateDirectories: false)
      try fs.createSymbolicLink(at: bad.appendingPathComponent("profile.lock"),
                                withDestinationURL: studio.appendingPathComponent("profile.lock"))
      picker.reload()
      precondition(picker.partial && picker.entries.count == 3)
      for name in ["bad", "alias", "shared"] {
        precondition((try? store.prepare(name: name, create: false)) == nil)
      }
      try lock.close()
      let hard = profiles.appendingPathComponent("linked")
      try fs.createDirectory(at: hard, withIntermediateDirectories: false)
      try fs.linkItem(at: studio.appendingPathComponent("profile.lock"),
                      to: hard.appendingPathComponent("profile.lock"))
      precondition((try? store.prepare(name: "linked", create: false)) == nil)
      try fs.removeItem(at: hard)
      picker.reload()
      precondition(picker.entries.last?.busy == false)
      try fs.moveItem(at: profiles, to: root.appendingPathComponent("saved"))
      try fs.createSymbolicLink(at: profiles, withDestinationURL: root.appendingPathComponent("saved"))
      precondition((try? store.prepare(name: "external", create: true)) == nil)
      precondition(!fs.fileExists(atPath: root.appendingPathComponent("saved/external").path))
      print("Profile picker passed case, naming, duplicate, lock, permissions and symlink checks.")
    } catch { preconditionFailure("Profile fixture failed, \(error)") }
  }
}
#endif
