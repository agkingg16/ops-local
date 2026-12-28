import Darwin
import Foundation
import SwiftUI

// Explicit shortcuts only. No answer, snapshot, provider or session state.
struct SavedQuestion: Codable, Identifiable, Equatable {
  let title: String
  let question: String
  // Earlier profile files contain only a title and question.
  var pinned: Bool? = nil
  var isPinned: Bool { pinned == true }
  var id: String { title.lowercased() }
  static let examples = [
    Self(title: "Investigate slowdowns", question: "How can I tell whether CPU load or memory pressure is slowing down my Mac? Explain what to check before changing anything."),
    Self(title: "Understand battery drain", question: "Give me a checklist for finding battery drain on a Mac. How do I compare idle and active use?"),
    Self(title: "Plan AI usage", question: "Help me budget weekly AI usage. Ask me for usage percentages, reset dates and expected workload first.")
  ]
  var valid: Bool {
    (1...60).contains(title.count) && title.utf8.count <= 512
      && !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
      && title == title.trimmingCharacters(in: .whitespacesAndNewlines)
      && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !question.utf8.contains(0) && question.utf8.count <= AskRequest.maxBytes
  }
}

struct QuestionLibrary {
  static let limit = 20
  static let pinLimit = 4
  var pinCount: Int { items.filter(\.isPinned).count }
  var ordered: [SavedQuestion] {
    items.filter(\.isPinned) + items.filter { !$0.isPinned }
  }
  private static let maxSize = 1_100_000
  private let file: URL
  private(set) var items: [SavedQuestion] = []

  init(profile: URL) throws {
    file = profile.appendingPathComponent("questions.json")
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 && errno == ENOENT { return }
    guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0,
      (1...Self.maxSize).contains(Int(info.st_size)),
      let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Self.maxSize),
      data.count == info.st_size else { throw CocoaError(.fileReadCorruptFile) }
    let saved = try JSONDecoder().decode([SavedQuestion].self, from: data)
    guard saved.count <= Self.limit, saved.allSatisfy(\.valid),
      saved.filter(\.isPinned).count <= Self.pinLimit,
      Set(saved.map(\.id)).count == saved.count else { throw CocoaError(.fileReadCorruptFile) }
    items = saved
  }

  mutating func add(_ item: SavedQuestion) throws {
    guard item.valid, items.count < Self.limit, !items.contains(where: { $0.id == item.id })
      else { throw CocoaError(.fileWriteInvalidFileName) }
    guard !item.isPinned || pinCount < Self.pinLimit else { throw CocoaError(.fileWriteUnknown) }
    try persist([item] + items)
  }

  mutating func togglePin(_ item: SavedQuestion) throws {
    guard let index = items.firstIndex(of: item), item.isPinned || pinCount < Self.pinLimit
      else { throw CocoaError(.fileWriteUnknown) }
    var next = items
    next[index].pinned = item.isPinned ? nil : true
    try persist(next)
  }

  mutating func edit(_ original: SavedQuestion, title: String, question: String) throws {
    let updated = SavedQuestion(title: title, question: question, pinned: original.pinned)
    guard let index = items.firstIndex(of: original),
      updated.valid, !items.contains(where: { $0 != original && $0.id == updated.id })
    else { throw CocoaError(.fileWriteInvalidFileName) }
    var next = items
    next[index] = updated
    try persist(next)
  }

  mutating func remove(_ item: SavedQuestion) throws {
    try persist(items.filter { $0 != item })
  }

  private mutating func persist(_ next: [SavedQuestion]) throws {
    guard try QuestionLibrary(profile: file.deletingLastPathComponent()).items == items
      else { throw CocoaError(.fileWriteFileExists) }
    let bytes = try JSONEncoder().encode(next)
    guard bytes.count <= Self.maxSize else { throw CocoaError(.fileWriteUnknown) }
    // Main sets umask 077 and holds the profile lock.
    try bytes.write(to: file, options: .atomic)
    items = next
  }
}

struct QuestionShortcuts: View {
  let draft: String
  let close: () -> Void
  let insert: (String) -> Void
  @State private var library: QuestionLibrary?
  @State private var title = ""
  @State private var libraryNotice = ""
  @State private var editing: SavedQuestion?
  @State private var removing: SavedQuestion?
  @State private var replacing: SavedQuestion?

  private var candidate: SavedQuestion {
    SavedQuestion(title: title.trimmingCharacters(in: .whitespacesAndNewlines), question: draft)
  }

  private func use(_ item: SavedQuestion) {
    insert(item.question)
  }

  private func row(_ item: SavedQuestion, example: Bool) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: item.title).font(.headline)
        Text(verbatim: item.question).font(.callout).foregroundStyle(.secondary).lineLimit(2)
      }.privacySensitive()
      Spacer()
      Button("Use") {
        removing = nil
        if draft.isEmpty || draft == item.question { use(item) } else { replacing = item }
      }.accessibilityLabel("Use \(item.title)")
      if !example {
        Button {
          replacing = nil
          removing = nil
          do { try library?.togglePin(item); libraryNotice = "" }
          catch { libraryNotice = "Couldn’t change this pin. Reopen shortcuts to refresh." }
        } label: { Image(systemName: item.isPinned ? "pin.fill" : "pin") }
        .disabled(!item.isPinned && (library?.pinCount ?? 0) >= QuestionLibrary.pinLimit)
        .help(item.isPinned ? "Unpin question" : (library?.pinCount == QuestionLibrary.pinLimit
          ? "Unpin a question first" : "Pin question to the top"))
        .accessibilityLabel((item.isPinned ? "Unpin " : "Pin ") + item.title)
        Button {
          replacing = nil
          removing = nil
          libraryNotice = ""
          editing = item
        } label: { Image(systemName: "pencil") }
        .help("Edit saved question")
        .accessibilityLabel("Edit \(item.title)")
        Button(role: .destructive) { replacing = nil; removing = item } label: { Image(systemName: "trash") }
          .accessibilityLabel("Remove \(item.title)")
      }
    }.padding(.vertical, 5)
  }

  var body: some View {
    if let editing {
      ShortcutEditor(original: editing, library: $library) { self.editing = nil }
    } else {
      shortcuts
    }
  }

  private var shortcuts: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Question shortcuts").font(.title2.bold())
        Spacer()
        Button("Back to Ask") { close() }.keyboardShortcut(.cancelAction)
      }
      Text("Use fills the editor without sending. Only questions you save are kept in this profile. Answers and attached readings are excluded.")
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !draft.isEmpty, let current = library {
        HStack {
          TextField("Name this question", text: $title)
          Button("Save question") {
            do { try library?.add(candidate); title = ""; libraryNotice = "" }
            catch { libraryNotice = "Couldn’t save. Reopen shortcuts to refresh." }
          }.disabled(!candidate.valid || current.items.count >= QuestionLibrary.limit ||
            current.items.contains { $0.id == candidate.id })
        }
        if current.items.count >= QuestionLibrary.limit {
          Text("Remove a question before adding another. The limit is 20.")
        } else if current.items.contains(where: { $0.id == candidate.id }) {
          Text("Choose a different name. This one is already saved.")
        } else if !title.isEmpty && !candidate.valid {
          Text("Use a short name and a question of up to 8,192 bytes.")
        }
      }
      if !libraryNotice.isEmpty { Text(libraryNotice).foregroundStyle(.orange) }
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            Text("Saved in this profile").font(.headline)
            Spacer()
            if let current = library, !current.items.isEmpty {
              Text("Pinned \(current.pinCount) of \(QuestionLibrary.pinLimit)")
                .font(.callout).foregroundStyle(.secondary)
            }
          }
          if let entries = library?.items, entries.isEmpty {
            Text("Write a question in Ask AI, then open Shortcuts to save it.").foregroundStyle(.secondary)
          }
          ForEach(library?.ordered ?? []) { row($0, example: false) }
          Divider()
          Text("Examples").font(.headline)
          ForEach(SavedQuestion.examples) { row($0, example: true) }
        }
      }
      if let item = removing {
        Divider()
        Text(verbatim: "Remove “\(item.title)” from this profile?")
        HStack {
          Button("Cancel") { removing = nil }
          Button("Remove", role: .destructive) {
            do { try library?.remove(item); libraryNotice = ""; removing = nil }
            catch { libraryNotice = "Couldn’t remove the question. Reopen shortcuts to refresh." }
          }
        }
      } else if let item = replacing {
        Divider()
        Text(verbatim: "Replace your draft with “\(item.title)”? Any attached reading will be cleared.")
        HStack {
          Button("Cancel") { replacing = nil }
          Button("Replace draft") { use(item) }
        }
      }
    }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onAppear {
      guard library == nil else { return }
      do { library = try QuestionLibrary(profile: liveState) }
      catch { libraryNotice = "Couldn’t read questions.json. Saved questions were left untouched." }
    }
  }
}

// This editor works on a private copy. Cancel and Save leave the Ask draft alone.
private struct ShortcutEditor: View {
  let original: SavedQuestion
  @Binding var library: QuestionLibrary?
  let close: () -> Void
  @State private var title: String
  @State private var question: String
  @State private var failed = false

  init(original: SavedQuestion, library: Binding<QuestionLibrary?>, close: @escaping () -> Void) {
    self.original = original
    self._library = library
    self.close = close
    self._title = State(initialValue: original.title)
    self._question = State(initialValue: original.question)
  }

  private var updated: SavedQuestion {
    SavedQuestion(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
      question: question.trimmingCharacters(in: .whitespacesAndNewlines), pinned: original.pinned)
  }

  private var duplicate: Bool {
    updated.id != original.id && library?.items.contains { $0.id == updated.id } == true
  }

  private func save() {
    guard var current = library else { failed = true; return }
    do {
      try current.edit(original, title: updated.title, question: updated.question)
      library = current
      close()
    } catch { failed = true }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Edit saved question").font(.title2.bold())
      Text("Changes stay in this profile. Your current Ask draft stays unchanged.")
        .foregroundStyle(.secondary)
      TextField("Shortcut name", text: $title).privacySensitive()
      Text("Question").font(.headline)
      TextEditor(text: $question).font(.body).autocorrectionDisabled().privacySensitive().padding(5)
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
        .accessibilityLabel("Saved question")
      if duplicate {
        Text("Choose a different name. This one is already saved.")
      } else if !updated.valid {
        Text("Enter a name of 1–60 characters and a question of up to 8,192 bytes.")
      }
      if failed {
        Text("Couldn’t save changes. Reopen shortcuts to refresh.").foregroundStyle(.orange)
      }
      HStack {
        Text("\(updated.question.utf8.count) / \(AskRequest.maxBytes) bytes")
          .font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Cancel", action: close).keyboardShortcut(.cancelAction)
        Button("Save changes", action: save).buttonStyle(.borderedProminent)
          .disabled(duplicate || !updated.valid || updated == original)
      }
    }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}
