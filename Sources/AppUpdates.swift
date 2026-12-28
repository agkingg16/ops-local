import AppKit
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

// Release metadata only. Never execute downloaded code or install over the running app.
private struct UpdateVersion: Comparable, CustomStringConvertible {
  let components: [Int]
  var description: String { components.map(String.init).joined(separator: ".") }

  init?(_ raw: String) {
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    let numbers = parts.compactMap { part -> Int? in
      guard (1...6).contains(part.utf8.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
            let n = Int(part), String(n) == part else { return nil }
      return n
    }
    guard numbers.count == 3 else { return nil }
    components = numbers
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.components.lexicographicallyPrecedes(rhs.components)
  }

  var download: URL {
    URL(string: "https://github.com/agkingg16/ops-local/releases/download/v\(self)/Ops-Local-\(self)-arm64.zip")!
  }

  static func release(_ body: Data) -> Self? {
    struct Release: Decodable {
      struct Asset: Decodable { let name, state, browser_download_url: String; let size: Int }
      let tag_name: String
      let draft, prerelease: Bool
      let assets: [Asset]
    }
    guard body.count <= 524_288, let response = try? JSONDecoder().decode(Release.self, from: body),
          !response.draft, !response.prerelease, response.tag_name.first == "v",
          let version = Self(String(response.tag_name.dropFirst())) else { return nil }
    let files = response.assets.filter { $0.name == version.download.lastPathComponent }
    guard files.count == 1, let asset = files.first, asset.state == "uploaded",
          asset.size > 0, asset.browser_download_url == version.download.absoluteString else { return nil }
    return version
  }
}

private final class UpdateTransport: NSObject, URLSessionTaskDelegate {
  static let endpoint = URL(string: "https://api.github.com/repos/agkingg16/ops-local/releases/latest")!

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                  completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                      ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
    urlSession(session, didReceive: challenge, completionHandler: completionHandler)
  }

  static func latest() async throws -> UpdateVersion {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 15
    config.timeoutIntervalForResource = 30
    let session = URLSession(configuration: config, delegate: UpdateTransport(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: endpoint)
    request.setValue("OpsLocal-UpdateCheck", forHTTPHeaderField: "User-Agent")
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    try Task.checkCancellation()
    let (stream, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse, http.url == endpoint,
          http.statusCode == 200, http.expectedContentLength <= 524_288 else { throw URLError(.badServerResponse) }
    var bytes = Data()
    for try await byte in stream {
      if bytes.count % 4096 == 0 { try Task.checkCancellation() }
      guard bytes.count < 524_288 else { throw URLError(.dataLengthExceedsMaximum) }
      bytes.append(byte)
    }
    guard let release = UpdateVersion.release(bytes) else { throw URLError(.cannotParseResponse) }
    return release
  }
}

// A GitHub tag or checksum alone does not authenticate a publisher. The signed,
// running copy supplies the trust anchor. Local ad hoc builds have no Team ID.
private enum UpdateSignature {
  static func information(_ code: SecStaticCode) -> NSDictionary? {
    var result: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &result) == errSecSuccess else { return nil }
    return result as NSDictionary?
  }

  static func ownTeam() -> String? {
    var running: SecCode?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running else { return nil }
    var code: SecStaticCode?
    guard SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code else { return nil }
    return information(code)?[kSecCodeInfoTeamIdentifier] as? String
  }

  static func signed(_ url: URL, team: String, identifier: String, notarized: Bool) -> NSDictionary? {
    guard team.utf8.count == 10, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }),
          url.isFileURL, url.standardizedFileURL == url.resolvingSymlinksInPath() else { return nil }
    let rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
      + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
      + " and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(identifier)\""
      + (notarized ? " and notarized" : "")
    var requirement: SecRequirement?
    var code: SecStaticCode?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
      | kSecCSCheckNestedCode).union(.noNetworkAccess)
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
          let requirement,
          SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
          SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return nil }
    return information(code)
  }

  static func matches(_ app: URL, team: String, version: UpdateVersion) -> Bool {
    guard let info = signed(app, team: team, identifier: "local.opslocal.monitor", notarized: true),
          let plist = info[kSecCodeInfoPList] as? NSDictionary,
          plist["CFBundlePackageType"] as? String == "APPL",
          plist["CFBundleIdentifier"] as? String == "local.opslocal.monitor",
          plist["CFBundleExecutable"] as? String == "OpsLocal",
          plist["CFBundleShortVersionString"] as? String == version.description else { return false }
    return signed(app.appendingPathComponent("Contents/MacOS/ops-sensors"), team: team,
                  identifier: "ops-sensors", notarized: false) != nil
  }
}

private struct UpdateSettings: Codable {
  var enabled = false
  var lastAttempt: Date?
  var announced: String?

  func due(_ now: Date) -> Bool {
    guard enabled else { return false }
    guard let lastAttempt else { return true }
    let elapsed = now.timeIntervalSince(lastAttempt)
    return elapsed < -300 || elapsed >= 86_400
  }

  static func load(_ file: URL) -> Self {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return Self() }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
          info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0,
          (1...4096).contains(info.st_size),
          let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 4096),
          data.count == info.st_size,
          let saved = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
    return saved
  }
}

@MainActor
final class AppUpdates: ObservableObject {
  static let shared = AppUpdates(profile: liveState)
  private let file: URL
  private let installed: UpdateVersion?
  private var timer: Timer?
  private var poll: Task<Void, Never>?
  private var window: NSWindow?
  @Published private var settings: UpdateSettings
  @Published fileprivate var update: UpdateVersion?
  @Published fileprivate var status = "No release check this session."
  @Published fileprivate var storageWarning = false
  @Published fileprivate private(set) var unsavedStop = false
  @Published fileprivate var busy = false
  @Published fileprivate var verification = ""

  private init(profile: URL) {
    let file = profile.appendingPathComponent("updates.json")
    self.file = file
    self.settings = UpdateSettings.load(file)
    installed = UpdateVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
  }

  var menuTitle: String { update.map { "Update available · \($0)" } ?? "Software updates…" }
  fileprivate var version: String { installed?.description ?? "Unknown" }
  fileprivate var enabled: Bool { settings.enabled }
  fileprivate var lastCheck: Date? { settings.lastAttempt }

  private func store(_ next: UpdateSettings) {
    do {
      try JSONEncoder().encode(next).write(to: file, options: .atomic)
      settings = next
      storageWarning = false
      unsavedStop = false
    } catch { storageWarning = true }
  }

  func start() {
    guard timer == nil, enabled else { return }
    #if !OPS_TEST
    timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.check(automatic: true) }
    }
    check(automatic: true)
    #endif
  }

  fileprivate func configure(_ value: Bool) {
    var next = settings
    next.enabled = value
    if !value {
      // Revocation takes effect even when the disk is full. The retry only
      // persists the off state and never initiates an update request.
      timer?.invalidate()
      timer = nil
      poll?.cancel()
      settings = next
    }
    store(next)
    if !value { unsavedStop = storageWarning }
    if enabled { start() }
  }

  func show() { present(activate: true) }

  private func present(activate: Bool) {
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 420),
                           styleMask: [.closable, .titled], backing: .buffered, defer: false)
      panel.title = profileName.map { "Software updates · \($0)" } ?? "Software updates · Ops Local"
      panel.contentView = NSHostingView(rootView: UpdatePanel(model: self))
      panel.isReleasedWhenClosed = false
      panel.center()
      window = panel
    }
    if activate {
      NSApp.activate(ignoringOtherApps: true)
      window?.makeKeyAndOrderFront(nil)
    } else { window?.orderFront(nil) }
  }

  fileprivate func check(automatic: Bool = false) {
    guard !busy, !automatic || settings.due(Date()) else { return }
    guard let installed else { status = "Couldn’t determine the installed version."; return }
    var next = settings
    next.lastAttempt = Date()
    store(next)
    guard !automatic || !storageWarning else { return }
    busy = true
    update = nil
    verification = ""
    status = "Checking GitHub…"
    poll = Task {
      defer { busy = false; poll = nil }
      do {
        try Task.checkCancellation()
        let release = try await UpdateTransport.latest()
        try Task.checkCancellation()
        guard release > installed else {
          status = release == installed ? "You’re up to date." : "This build is newer than the latest release."
          return
        }
        update = release
        status = "Ops Local \(release) is available."
        if enabled && settings.announced != release.description {
          var saved = settings
          saved.announced = release.description
          store(saved)
          if automatic { present(activate: false) }
        }
      } catch {
        if Task.isCancelled { status = "Update check canceled."; return }
        status = "Couldn’t confirm the latest release. Check your connection or try later."
      }
    }
  }

  fileprivate func verify() {
    guard !busy, let update else { return }
    guard let team = UpdateSignature.ownTeam() else {
      verification = "This build has no Developer ID team to compare. Use the official release and follow macOS security prompts."
      return
    }
    let picker = NSOpenPanel()
    picker.allowedContentTypes = [.applicationBundle]
    picker.prompt = "Verify app"
    picker.message = "Select the extracted Ops Local.app for version \(update). It won’t be opened."
    picker.allowsMultipleSelection = false
    picker.canChooseDirectories = false
    guard picker.runModal() == .OK, let candidate = picker.url else { return }
    verification = "Checking signatures and notarization…"
    busy = true
    Task {
      let valid = await Task.detached(priority: .userInitiated) {
        UpdateSignature.matches(candidate, team: team, version: update)
      }.value
      busy = false
      verification = valid
        ? "Selected app verified for \(update). The app and sensor helper match this Developer ID team. Quit all profiles, then replace the old app in Finder."
        : "Couldn’t verify this app, helper, version or notarization. Do not install this copy."
    }
  }

  #if OPS_TEST
  static func test() {
    let version = UpdateVersion("0.8.0")!
    precondition(version < UpdateVersion("0.10.0")! && version > UpdateVersion("0.7.99")!)
    precondition(version == UpdateVersion("0.8.0")!)
    for invalid in ["v0.8.1", "0.08.1", "1.0", "1..2", "0.9.0-rc1", "1.0.0/abc", "0.8.-1", "1.2.3\n", "1234567.0.0"] {
      precondition(UpdateVersion(invalid) == nil)
    }
    let asset: [String:Any] = ["name": version.download.lastPathComponent, "state":"uploaded",
                              "size":1500, "browser_download_url":version.download.absoluteString]
    let release: [String:Any] = ["tag_name":"v0.8.0", "draft":false, "prerelease":false, "assets":[asset]]
    func decode(_ value: [String:Any]) -> UpdateVersion? {
      UpdateVersion.release(try! JSONSerialization.data(withJSONObject:value))
    }
    precondition(decode(release) == version)
    for (key, value) in ["draft": true as Any, "prerelease": true, "assets": [asset,asset],
                         "tag_name":"v0.8.1"] {
      var edited = release
      edited[key] = value
      precondition(decode(edited) == nil)
    }
    for bad in ["http://github.com/other", version.download.absoluteString + "?redirect=x",
                "https://example.invalid/test", "https://github.com/example/other/releases/download/v0.8.0/Ops-Local-0.8.0-arm64.zip"] {
      var copy = asset
      copy["browser_download_url"] = bad
      var edited = release
      edited["assets"] = [copy]
      precondition(decode(edited) == nil)
    }
    precondition(UpdateVersion.release(Data(repeating: 32, count: 524_289)) == nil)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = AppUpdates(profile: dir)
    precondition(!model.enabled)
    model.configure(true)
    precondition(AppUpdates(profile: dir).enabled)
    let fs = FileManager.default
    let previous = dir.appendingPathComponent("previous")
    try! fs.linkItem(at: model.file, to: previous)
    precondition(!AppUpdates(profile: dir).enabled)
    try! fs.removeItem(at: previous)
    try! fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: model.file.path)
    precondition(!AppUpdates(profile: dir).enabled)
    try! fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: model.file.path)
    try! fs.moveItem(at: model.file, to: previous)
    try! fs.createSymbolicLink(at: model.file, withDestinationURL: previous)
    precondition(!AppUpdates(profile: dir).enabled)
    try! fs.removeItem(at: model.file)
    try! fs.createDirectory(at: model.file, withIntermediateDirectories: false)
    let pending = Task<Void, Never> {}
    model.poll = pending
    model.configure(false)
    precondition(pending.isCancelled && !model.enabled && model.unsavedStop)
    try! fs.removeItem(at: model.file)
    try! fs.moveItem(at: previous, to: model.file)
    model.configure(false)
    precondition(!model.unsavedStop && !model.enabled && model.timer == nil)
    precondition(!AppUpdates(profile: dir).enabled)
    let now = Date()
    let settings = UpdateSettings(enabled: true, lastAttempt: now)
    precondition(!settings.due(now.addingTimeInterval(86_399)))
    precondition(settings.due(now.addingTimeInterval(86_400)))
    precondition(!UpdateSettings().due(now))
    let host = NSHostingView(rootView: UpdatePanel(model: model))
    precondition(host.fittingSize.width >= 400)
    print("Update checks passed opt-in persistence, daily cadence, release filtering, versions and URL restrictions")
  }
  #endif
}

private struct UpdatePanel: View {
  @ObservedObject var model: AppUpdates

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Label("Ops Local \(model.version)", systemImage: "arrow.down.app").font(.title2.bold())
      Toggle("Automatically check for updates once a day",
             isOn: Binding(get: { model.enabled }, set: model.configure))
        .disabled(model.busy && !model.enabled)
      Text("Checks contact GitHub for public release metadata while Ops Local runs. Hardware readings and profile information stay on this Mac.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if model.unsavedStop {
        HStack {
          Text("Off for this session. Saved checks may resume on launch.").foregroundStyle(.orange)
          Button("Retry saving off") { model.configure(false) }
        }
      } else if model.storageWarning {
        Text("Couldn’t save this change. The previous setting remains active.").foregroundStyle(.orange)
      }
      Divider()
      HStack {
        Button("Check now") { model.check() }.disabled(model.busy)
        if model.busy { ProgressView().controlSize(.small) }
        if let stamp = model.lastCheck {
          Text("Last attempt \(stamp.formatted(date: .abbreviated, time: .shortened))")
            .font(.callout).foregroundStyle(.secondary)
        }
      }
      Text(model.status).font(.headline)
      if let update = model.update {
        HStack {
          Link("Download \(update.description)", destination: update.download)
          Link("Release notes", destination: URL(string: "https://github.com/agkingg16/ops-local/releases/tag/v\(update)")!)
          Spacer()
          Button("Verify app…") { model.verify() }.disabled(model.busy)
        }
        Text(model.verification.isEmpty
          ? "Unzip the download and select the app to verify its version, Developer ID signatures and notarization before replacing the existing copy."
          : model.verification)
          .font(.callout).fixedSize(horizontal: false, vertical: true)
      } else {
        Link("View releases on GitHub", destination: URL(string: "https://github.com/agkingg16/ops-local/releases")!)
      }
      Spacer()
      Text("Downloads open in your browser. No automatic installation.")
        .font(.caption).foregroundStyle(.secondary)
    }.padding(22).frame(width: 510, height: 420)
  }
}

extension AppUpdates {
  @MainActor static func retryPendingOptOut() -> Bool {
    if shared.unsavedStop { shared.configure(false) }
    return shared.unsavedStop
  }
}
