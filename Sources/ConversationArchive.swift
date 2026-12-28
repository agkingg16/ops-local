import AppKit
import SwiftUI

// A manual library. It is never opened on startup or indexed by Home or Ask AI.
private struct Clipping: Codable, Identifiable, Equatable {
  let id: UUID
  let title: String
  let text: String
  let saved: Date
  init(title: String, text: String) {
    self.id = UUID()
    self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    self.text = text
    self.saved = Date()
  }
  var valid: Bool {
    (1...100).contains(title.count) && title.utf8.count <= 512 &&
      title == title.trimmingCharacters(in: .whitespacesAndNewlines) &&
      !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
      text.utf8.count <= 131072 && !text.utf8.contains(0) &&
      (0...253402300799).contains(saved.timeIntervalSince1970)
  }
  func matches(_ query: String) -> Bool {
    query.isEmpty || title.localizedCaseInsensitiveContains(query) || text.localizedCaseInsensitiveContains(query)
  }
}

private struct Clippings {
  private let folder: URL
  private var file: URL { folder.appendingPathComponent("archive.json") }
  private static let maximum = 4_194_304
  private(set) var items: [Clipping] = []
  init(_ folder: URL) throws {
    self.folder = folder
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
      (1...Self.maximum).contains(Int(info.st_size)),
      let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.maximum),
      bytes.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
    let entries = try JSONDecoder().decode([Clipping].self, from: bytes)
    guard entries.count <= 100, entries.allSatisfy(\.valid),
      Set(entries.map(\.id)).count == entries.count else { throw CocoaError(.fileReadCorruptFile) }
    items = entries
  }

  mutating func replace(_ next: [Clipping]) throws {
    guard next.count <= 100, next.allSatisfy(\.valid), Set(next.map(\.id)).count == next.count,
      try Clippings(folder).items == items else { throw CocoaError(.fileWriteUnknown) }
    let data = try JSONEncoder().encode(next)
    guard data.count <= Self.maximum else { throw CocoaError(.fileWriteOutOfSpace) }
    try data.write(to: file, options: .atomic)
    items = next
  }
}

@MainActor private final class ArchiveSession: ObservableObject {
  @Published private(set) var store: Clippings?
  @Published private(set) var warning = ""
  @Published private(set) var composing = false
  @Published var title = "" { didSet { if title != oldValue { consent = false } } }
  @Published var text = "" { didSet { if text != oldValue { consent = false } } }
  @Published var consent = false
  @Published var query = ""
  @Published var selection: Clipping.ID?

  init(folder: URL) {
    do { store = try Clippings(folder) }
    catch {
      warning = "Couldn’t open this profile’s archive. Check its permissions and contents before reopening. Nothing was changed."
    }
  }

  var matches: [Clipping] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return store?.items.filter { $0.matches(term) } ?? []
  }
  var selected: Clipping? { matches.first { $0.id == selection } }
  var hasSpace: Bool { (store?.items.count ?? 100) < 100 }
  var hasDraft: Bool { composing && (!title.isEmpty || !text.isEmpty) }
  var canSave: Bool { composing && consent && hasSpace && Clipping(title: title, text: text).valid }

  func begin() {
    guard !composing, hasSpace else { return }
    resetDraft()
    composing = true
  }

  func resetDraft() {
    composing = false
    title = ""
    text = ""
    consent = false
    warning = ""
  }

  func save() {
    guard canSave, var updated = store else { return }
    let candidate = Clipping(title: title, text: text)
    consent = false
    do {
      try updated.replace([candidate] + updated.items)
      store = updated
      query = ""
      selection = candidate.id
      resetDraft()
    } catch CocoaError.fileWriteOutOfSpace {
      warning = "Couldn’t save. Check free space and the 4 MiB archive limit. Your draft is still here."
    } catch {
      warning = "Couldn’t save. The archive may have changed. Keep a copy of your draft before reopening."
    }
  }

  func deleteConfirmed(_ id: Clipping.ID) {
    guard !composing, selected?.id == id, var updated = store else { return }
    do {
      try updated.replace(updated.items.filter { $0.id != id })
      store = updated
      selection = nil
      warning = ""
    } catch {
      warning = "Couldn’t delete this clipping. Reopen the archive to check the latest contents."
    }
  }

  func clear() {
    resetDraft()
    query = ""
    selection = nil
    store = nil
  }
}

private struct ArchivePanel: View {
  @ObservedObject var session: ArchiveSession
  @State private var deleting: Clipping.ID?
  @State private var discard = false
  @FocusState private var focusTitle: Bool

  private var editor: some View {
    VStack(alignment: .leading, spacing: 12) {
      TextField("Title", text: $session.title)
        .textFieldStyle(.roundedBorder).focused($focusTitle)
        .accessibilityLabel("Clipping title").autocorrectionDisabled().privacySensitive()
      Text("Up to 100 characters for the title and 128 KiB of plain text.")
        .font(.callout).foregroundStyle(.secondary)
      TextEditor(text: $session.text)
        .font(.body).autocorrectionDisabled().privacySensitive()
        .accessibilityLabel("Clipping text")
        .padding(6).frame(minHeight: 130)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
      if session.hasDraft && !Clipping(title: session.title, text: session.text).valid {
        Text("Enter a single-line title and some text within the limits above.")
          .font(.callout).foregroundStyle(.secondary)
      }
      Toggle("I agree to save this clipping unencrypted in this profile.", isOn: $session.consent)
      HStack {
        Spacer()
        Button("Cancel") {
          if session.hasDraft { discard = true } else { session.resetDraft() }
        }.keyboardShortcut(.cancelAction)
        Button("Save clipping") { session.save() }
          .buttonStyle(.borderedProminent).disabled(!session.canSave)
      }
    }
    .onAppear { focusTitle = true }
    .alert("Discard this draft?", isPresented: $discard) {
      Button("Keep editing", role: .cancel) {}
      Button("Discard", role: .destructive) { session.resetDraft() }
    } message: { Text("The title and text have not been saved.") }
  }

  private var library: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        TextField("Search titles and text", text: $session.query)
          .textFieldStyle(.roundedBorder).autocorrectionDisabled().privacySensitive()
          .accessibilityLabel("Search saved titles and text")
        if !session.query.isEmpty {
          Button("Clear search") { session.query = "" }
        }
        Text("\(session.store?.items.count ?? 0) of 100").foregroundStyle(.secondary)
      }
      if session.matches.isEmpty {
        if session.store?.items.isEmpty == true {
          ContentUnavailableView("No saved clippings", systemImage: "doc.text",
            description: Text("Choose Add text to save a conversation excerpt yourself."))
        } else {
          ContentUnavailableView("No matches", systemImage: "magnifyingglass",
            description: Text("Check your spelling or clear the search."))
        }
      } else {
        HStack(spacing: 16) {
          List(session.matches, selection: $session.selection) { item in
            VStack(alignment: .leading, spacing: 4) {
              Text(verbatim: item.title).font(.headline).lineLimit(2).privacySensitive()
              Text(item.saved.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
            }.padding(.vertical, 4).tag(item.id)
          }.listStyle(.inset).frame(minWidth: 200, idealWidth: 230, maxWidth: 270)
            .accessibilityLabel("Saved clippings")
          Divider()
          if let selected = session.selected {
            VStack(alignment: .leading, spacing: 10) {
              Text(verbatim: selected.title).font(.headline).lineLimit(3).privacySensitive()
              ScrollView {
                Text(verbatim: selected.text).textSelection(.enabled).privacySensitive()
                  .frame(maxWidth: .infinity, alignment: .leading)
              }.id(selected.id)
              Button("Delete clipping…", role: .destructive) { deleting = selected.id }
            }.frame(maxWidth: .infinity)
          } else {
            Text("Select a clipping to read it.").foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
          }
        }
      }
    }
    .alert("Delete the selected clipping?", isPresented: Binding(
      get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { id in
      Button("Cancel", role: .cancel) {}
      Button("Delete", role: .destructive) { session.deleteConfirmed(id) }
    } message: { _ in Text("This removes one clipping from this profile. Copies in backups may remain.") }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text(session.composing ? "Add text" : "Conversation archive").font(.title.bold())
        Spacer()
        if session.store != nil && !session.composing {
          Button("Add text") { session.begin() }
            .buttonStyle(.borderedProminent).disabled(!session.hasSpace)
        }
      }
      Text("Saved text is unencrypted in this profile and may appear in backups. Nothing is captured automatically. Home and Ask AI don’t read this archive.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !session.warning.isEmpty {
        Label(session.warning, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if session.store == nil {
        Spacer()
      } else if session.composing {
        editor
      } else {
        if !session.hasSpace {
          Text("This archive is full. Delete a clipping to make room.").font(.callout)
        }
        library
      }
    }.padding(20)
  }
}


@MainActor final class ConversationArchive: NSObject, NSWindowDelegate {
  private static var active: ConversationArchive?
  private let session: ArchiveSession
  private let window: NSWindow

  private init(folder: URL) {
    session = ArchiveSession(folder: folder)
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    super.init()
    window.title = "Conversation archive · \(profileName ?? "Default profile")"
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.isExcludedFromWindowsMenu = true
    window.delegate = self
    let host = NSHostingView(rootView: ArchivePanel(session: session))
    host.sizingOptions = []
    window.contentView = host
    window.contentMinSize = NSSize(width: 635, height: 520)
    window.center()
  }

  static func show() {
    if active == nil { active = ConversationArchive(folder: liveState) }
    guard let window = active?.window else { return }
    NSApp.activate(ignoringOtherApps: true)
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
  }

  static func allowQuit() -> Bool {
    guard let archive = active, archive.session.hasDraft else { return true }
    show()
    return archive.mayDiscard { archive.confirmDiscard() }
  }

  private func mayDiscard(_ confirm: () -> Bool) -> Bool {
    !session.hasDraft || confirm()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    mayDiscard { confirmDiscard() }
  }

  private func confirmDiscard() -> Bool {
    let alert = NSAlert()
    alert.messageText = "Discard this draft?"
    alert.informativeText = "Closing the archive clears your unsaved title and text."
    alert.addButton(withTitle: "Keep editing")
    alert.addButton(withTitle: "Discard")
    return alert.runModal() == .alertSecondButtonReturn
  }

  func windowWillClose(_ notification: Notification) {
    window.makeFirstResponder(nil)
    window.undoManager?.removeAllActions()
    window.contentView = nil
    session.clear()
    window.delegate = nil
    if Self.active === self { Self.active = nil }
  }

  #if OPS_TEST
  static func test() {
    do { try exerciseArchive() }
    catch { preconditionFailure("Synthetic clipping fixture failed.") }
  }

  private static func exerciseArchive() throws {
    let manager = FileManager.default
    // Foundation may shorten /private/var to its symlink on macOS.
    guard let physical = realpath(manager.temporaryDirectory.path, nil) else { throw CocoaError(.fileReadUnknown) }
    defer { free(physical) }
    let base = URL(fileURLWithPath: String(cString: physical), isDirectory: true).appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: base) }
    let folder = base.appendingPathComponent("profile")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    let file = folder.appendingPathComponent("archive.json")
    let session = ArchiveSession(folder: folder)
    precondition(session.store?.items.isEmpty == true && !manager.fileExists(atPath: file.path))
    session.begin()
    session.title = "  Review  "
    session.text = "Fictional customer request"
    session.save()
    precondition(!manager.fileExists(atPath: file.path))
    session.consent = true
    session.text += " and response"
    precondition(!session.canSave && !session.consent)
    session.consent = true
    session.save()
    precondition(!session.hasDraft && !session.consent && session.text.isEmpty)
    let initial = try Clippings(folder)
    let first = initial.items[0]
    precondition(first.title == "Review" && first.text == "Fictional customer request and response")
    let attributes = try manager.attributesOfItem(atPath: file.path)
    precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    session.begin()
    session.title = "Next"
    session.text = "Another synthetic note"
    precondition(!session.canSave)
    session.consent = true
    session.save()
    precondition(session.store?.items.count == 2)
    session.query = "REQUEST"
    precondition(session.matches == [first] && session.selected == nil)
    session.deleteConfirmed(first.id)
    precondition(session.store?.items.count == 2)
    session.query = "review"
    session.selection = first.id
    session.deleteConfirmed(first.id)
    let reopened = try Clippings(folder)
    precondition(reopened.items.count == 1 && reopened.items[0].title == "Next")
    var stale = initial
    do {
      try stale.replace([])
      preconditionFailure("Stale update accepted")
    } catch {}
    session.begin()
    session.title = "Unsaved"
    session.text = "Private draft"
    session.consent = true
    session.clear()
    precondition(session.store == nil && session.selection == nil && session.query.isEmpty &&
      session.title.isEmpty && session.text.isEmpty && !session.consent && !session.composing)

    // Exercise O_NOFOLLOW_ANY against both a leaf and an ancestor link.
    let link = base.appendingPathComponent("linked-profile")
    try manager.createSymbolicLink(at: link, withDestinationURL: folder)
    precondition((try? Clippings(link)) == nil)
    let other = base.appendingPathComponent("other")
    try manager.createDirectory(at: other, withIntermediateDirectories: false)
    let isolated = try Clippings(other)
    precondition(isolated.items.isEmpty)
    let leaf = other.appendingPathComponent("archive.json")
    try manager.createSymbolicLink(at: leaf, withDestinationURL: file)
    precondition((try? Clippings(other)) == nil)
    try manager.removeItem(at: leaf)
    try manager.linkItem(at: file, to: leaf)
    precondition((try? Clippings(other)) == nil)
    try manager.removeItem(at: leaf)
    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    precondition((try? Clippings(folder)) == nil)
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    try Data("invalid-private-fixture".utf8).write(to: file, options: .atomic)
    let unavailable = ArchiveSession(folder: folder)
    unavailable.begin()
    precondition(unavailable.store == nil && !unavailable.composing && !unavailable.warning.isEmpty)
    precondition(!unavailable.warning.contains("invalid-private-fixture"))
    precondition(!Clipping(title: "Invalid\nTitle", text: "sample").valid)
    precondition(!Clipping(title: "Invalid", text: String(repeating: "a", count: 131073)).valid)
    precondition(!Clipping(title: "Invalid", text: " \n").valid)
    var destination = try Clippings(other)
    let full = (0..<101).map { Clipping(title: String($0), text: "sample") }
    for invalid in [full, [first, first]] {
      do {
        try destination.replace(invalid)
        preconditionFailure("Invalid archive accepted")
      } catch {}
    }
    let large = String(repeating: "a", count: 131072)
    let oversized = (0..<32).map { Clipping(title: String($0), text: large) }
    do {
      try destination.replace(oversized)
      preconditionFailure("Oversized archive accepted")
    } catch CocoaError.fileWriteOutOfSpace {}
    precondition(!manager.fileExists(atPath: leaf.path))

    // A hidden window exercises SwiftUI's real library/editor and teardown
    // without entering the event loop or loading any existing profile.
    let preview = ConversationArchive(folder: other)
    let state = preview.session
    preview.window.contentView?.layoutSubtreeIfNeeded()
    precondition(preview.mayDiscard { preconditionFailure("Unexpected prompt") })
    state.begin()
    state.title = "Synthetic"
    state.text = "Draft"
    precondition(!preview.mayDiscard { false } && state.text == "Draft")
    precondition(preview.mayDiscard { true })
    state.consent = true
    preview.window.contentView?.layoutSubtreeIfNeeded()
    try destination.replace([first])
    state.save()
    precondition(!state.warning.isEmpty && state.text == "Draft" && !state.consent)
    preview.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: preview.window))
    precondition(preview.window.contentView == nil && state.store == nil && !state.hasDraft)
    let preserved = try Clippings(other)
    precondition(preserved.items == [first])
    print("Manual archive passed consent, search, profile isolation, conflict, deletion, clearing and link checks.")
  }
  #endif
}
