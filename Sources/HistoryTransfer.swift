import AppKit
import CryptoKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

// Version 1 uses canonical JSON Lines. Hash header and rows including line
// endings to detect truncation or edits. This does not authenticate the author.
private enum HistoryFile {
  static let span = 365 * 86400
  static let maximum = 768 * 1024 * 1024
  struct Header: Codable {
    let version, from, through: Int
    func validate(now: Int) throws {
      guard version == 1, from > 0, through >= from, through <= now,
        through - from < span else { throw Failure.range }
    }
  }
  struct Summary: Codable, Equatable, Sendable {
    let count, first, last: Int
    let sha256: String
  }
  enum Failure: LocalizedError {
    case range, invalid, empty, changed, write
    var errorDescription: String? {
      switch self {
      case .range: return "Use a version 1 file or choose a period up to 365 days ending no later than now."
      case .empty: return "No samples in this period. Try a different date range."
      case .invalid: return "Choose an intact Ops Local hardware history file up to 768 MiB."
      case .changed: return "The file changed after preview. Preview it again before importing."
      case .write: return "Couldn’t save the export. Check available space or choose another location."
      }
    }
  }
  private struct SequenceCheck {
    var hash = SHA256()
    var first = 0, last = 0, count = 0
    mutating func check(_ row: History.ImportRow, header: Header) throws {
      guard (header.from...header.through).contains(row.at),
        count == 0 || row.at / 60 > last / 60 else { throw Failure.invalid }
      try History.validateImportRow(row, now: header.through)
      if count == 0 { first = row.at }
      last = row.at
      count += 1
    }
    func summary() throws -> Summary {
      guard count > 0 else { throw Failure.empty }
      return Summary(count: count, first: first, last: last,
        sha256: Data(hash.finalize()).base64EncodedString())
    }
  }
  static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  static func export(_ history: History, to url: URL, from: Int, through: Int,
    progress: (Int) -> Void = { _ in }) throws -> Summary {
    let header = Header(version: 1, from: from, through: through)
    try header.validate(now: Int(Date().timeIntervalSince1970))
    let files = FileManager.default
    guard url.isFileURL, url.pathExtension.lowercased() == "jsonl" else { throw Failure.write }
    let stage = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
      appropriateFor: url, create: true)
    defer { try? files.removeItem(at: stage) }
    let temp = stage.appendingPathComponent("hardware.jsonl")
    let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.write }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let coder = encoder()
    var state = SequenceCheck()
    var buffer = Data(), size = 0
    func emit(_ item: some Encodable) throws {
      var line = try coder.encode(item)
      line.append(10)
      size += line.count
      guard line.count <= 4096, size <= maximum else { throw Failure.write }
      state.hash.update(data: line)
      buffer.append(line)
      if buffer.count >= 65536 {
        try file.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
      }
    }
    try emit(header)
    // One immutable view of the selected interval, even if retention runs or
    // the user clears history while we encode the archive.
    try history.exportSamples(from: from, through: through) { row in
      try Task.checkCancellation()
      try state.check(row, header: header)
      try emit(row)
      if state.count == 1 || state.count.isMultiple(of: 4096) { progress(state.count) }
    }
    let result = try state.summary()
    try emit(result)
    try file.write(contentsOf: buffer)
    try file.synchronize()
    try file.close()
    guard rename(temp.path, url.path) == 0 else { throw Failure.write }
    return result
  }

  static func read(_ url: URL, add: (History.ImportRow) throws -> Void = { _ in }) throws -> Summary {
    guard url.isFileURL else { throw Failure.invalid }
    let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.invalid }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      (1...Int64(maximum)).contains(info.st_size) else { throw Failure.invalid }
    let coder = encoder(), decoder = JSONDecoder()
    var header: Header?, footer: Summary?
    var state = SequenceCheck(), tail = Data(), total = 0
    while let chunk = try file.read(upToCount: 65536), !chunk.isEmpty {
      try Task.checkCancellation()
      total += chunk.count
      guard total <= info.st_size else { throw Failure.invalid }
      tail.append(chunk)
      while let newline = tail.firstIndex(of: 10) {
        let line = tail[..<newline]
        guard line.count < 4096, footer == nil else { throw Failure.invalid }
        if let header {
          if let row = try? decoder.decode(History.ImportRow.self, from: line) {
            guard try coder.encode(row) == line else { throw Failure.invalid }
            try state.check(row, header: header)
            try add(row)
          } else {
            let value = try decoder.decode(Summary.self, from: line)
            guard try coder.encode(value) == line, try state.summary() == value else { throw Failure.invalid }
            footer = value
          }
        } else {
          let value = try decoder.decode(Header.self, from: line)
          guard try coder.encode(value) == line else { throw Failure.invalid }
          try value.validate(now: Int(Date().timeIntervalSince1970))
          header = value
        }
        state.hash.update(data: tail[...newline])
        tail = tail[(newline + 1)...]
      }
      guard tail.count < 4096 else { throw Failure.invalid }
    }
    guard total == info.st_size, tail.isEmpty, let footer else { throw Failure.invalid }
    return footer
  }

  static func merge(_ history: History, url: URL, preview: Summary) throws -> String {
    let result = try history.importSamples { add in
      // Revalidate while staging. Any mismatch prevents the final merge.
      guard try read(url, add: add) == preview else { throw Failure.changed }
    }
    if result.inserted > 0 {
      NotificationCenter.default.post(name: Notification.Name("opsLocalHardwareImported"), object: history)
    }
    return "Added \(result.inserted) · Already present \(result.existing) · Outside retention \(result.expired)"
  }
}

@MainActor enum HistoryTransfer {
  private static var window: NSWindow?
  static func show() {
    if window == nil {
      let panel = NSWindow(contentViewController: NSHostingController(rootView: HistoryFilesView()))
      panel.title = "Hardware history files"
      panel.isReleasedWhenClosed = false
      panel.isRestorable = false
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

@MainActor private struct HistoryFilesView: View {
  @State private var start = Date().addingTimeInterval(-7 * 86400)
  @State private var end = Date()
  @State private var busy = false
  @State private var notice = ""
  @State private var preview: HistoryFile.Summary?
  @State private var selected: URL?
  private var type: UTType { UTType(filenameExtension: "jsonl") ?? .data }

  private func export() {
    let from = Int(start.timeIntervalSince1970) / 60 * 60
    let through = min(Int(end.timeIntervalSince1970) / 60 * 60 + 59, Int(Date().timeIntervalSince1970))
    guard from > 0, from <= through, through - from < HistoryFile.span else {
      notice = "Choose a period up to 365 days ending no later than now."
      return
    }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [type]
    panel.nameFieldStringValue = "Hardware History.jsonl"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    busy = true
    notice = "Preparing a snapshot of hardware history…"
    Task {
      defer { busy = false }
      do {
        let result = try await Task.detached(priority: .utility) {
          try HistoryFile.export(.shared, to: url, from: from, through: through) { count in
            Task { @MainActor in
              if busy { notice = "Exporting hardware samples · \(count.formatted()) encoded" }
            }
          }
        }.value
        notice = "Exported \(result.count.formatted()) samples."
      } catch { notice = (error as? HistoryFile.Failure)?.localizedDescription ?? HistoryFile.Failure.write.localizedDescription }
    }
  }

  private func choose() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [type]
    panel.resolvesAliases = false
    panel.prompt = "Preview"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    busy = true
    notice = "Checking hardware samples…"
    Task {
      defer { busy = false }
      do {
        let checked = try await Task.detached(priority: .utility) { try HistoryFile.read(url) }.value
        selected = url
        preview = checked
        notice = ""
      } catch { notice = HistoryFile.Failure.invalid.localizedDescription }
    }
  }

  private func confirm(_ url: URL, _ summary: HistoryFile.Summary) {
    busy = true
    selected = nil
    preview = nil
    notice = "Importing missing samples…"
    Task {
      defer { busy = false }
      do {
        notice = try await Task.detached(priority: .utility) {
          try HistoryFile.merge(.shared, url: url, preview: summary)
        }.value
      } catch History.Failure.importPaused {
        notice = "Check the clock and retention setting before importing."
      } catch HistoryFile.Failure.changed {
        notice = HistoryFile.Failure.changed.localizedDescription
      } catch { notice = "Import failed. No samples added. Preview the file again or check available space." }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Export hardware history").font(.title2.bold())
      Text("Up to 365 days of timestamps and numeric hardware readings. The JSON Lines file is unencrypted and can reveal when you used your Mac.")
        .foregroundStyle(.secondary)
      DatePicker("From", selection: $start, in: ...end)
      DatePicker("Through", selection: $end, in: start...max(start, Date()))
      HStack {
        Button("Use now") { end = max(start, Date()) }
        Spacer()
        Button("Export…", action: export)
      }
      Divider()
      Text("Import missing minutes").font(.headline)
      Text("Preview before adding samples to this profile. Existing minutes are preserved. Samples older than your retention period are skipped.")
      if let preview, let selected {
        let first = Date(timeIntervalSince1970: Double(preview.first))
        let last = Date(timeIntervalSince1970: Double(preview.last))
        Text("\(preview.count.formatted()) samples · \(first.formatted()) – \(last.formatted())").bold()
        Text("Only import files you trust. Added samples cannot be undone individually.")
        HStack {
          Button("Cancel") { self.preview = nil; self.selected = nil }
          Spacer()
          Button("Import missing minutes") { confirm(selected, preview) }.buttonStyle(.borderedProminent)
        }
      } else { Button("Preview file…", action: choose) }
      if busy { ProgressView().controlSize(.small) }
      if !notice.isEmpty { Text(notice) }
    }.disabled(busy).padding(20).frame(width: 480).fixedSize(horizontal: false, vertical: true)
  }
}

#if OPS_TEST
extension HistoryTransfer {
  static func test() throws {
    let files = FileManager.default
    let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: base, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: base) }
    var clock = 1_700_000_040
    let first = clock
    let source = History(directory: base.appendingPathComponent("source"), clock: { clock })
    let target = History(directory: base.appendingPathComponent("target"), clock: { clock })
    let file = base.appendingPathComponent("sample.jsonl")
    let chunk = 30 * 86400
    for offset in [0, chunk - 60, chunk, chunk + 60] {
      clock = first + offset
      precondition(source.record(["at": clock, "cpu": 0.0, "ram": 22.5, "path": "private"]))
    }
    let full = try HistoryFile.export(source, to: file, from: first, through: clock)
    let data = try Data(contentsOf: file)
    precondition(full.count == 4 && full.first == first && full.last == clock)
    precondition(data.range(of: Data("private".utf8)) == nil)
    let preview = try HistoryFile.read(file)
    precondition(full == preview)
    let other = try HistoryFile.export(source, to: file, from: first + 1, through: clock - 1)
    precondition(other.count == 2)
    precondition((try? HistoryFile.merge(target, url: file, preview: full)) == nil)
    let empty = try target.rows(hours: 720)
    precondition(empty.isEmpty)
    for invalid in [Data(data.dropLast()), data + data, Data(repeating: 65, count: 4097),
      Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"cpu\":0", with: "\"cpu\":3").utf8)] {
      try invalid.write(to: file)
      precondition((try? HistoryFile.read(file)) == nil)
    }
    try data.write(to: file)
    let link = base.appendingPathComponent("link.jsonl")
    try files.createSymbolicLink(at: link, withDestinationURL: file)
    precondition((try? HistoryFile.read(link)) == nil)
    precondition(target.record(["at": clock, "cpu": 99.0]))
    _ = try HistoryFile.merge(target, url: file, preview: full)
    _ = try HistoryFile.merge(target, url: file, preview: full)
    let latest = try target.rows(hours: 1)
    let early = try target.rows(from: first, through: first, keys: ["cpu"])
    precondition(latest.count == 3 && latest.last?["cpu"] as? Double == 99)
    precondition(early.first?["cpu"] as? Double == 0)
    precondition((try? HistoryFile.export(source, to: file, from: clock - HistoryFile.span, through: clock)) == nil)
    precondition((try? HistoryFile.export(source, to: file, from: first + 1, through: first + 2)) == nil)
    let preserved = try Data(contentsOf: file)
    precondition(preserved == data)
    // Force a wipe after the first row has been encoded. The original file
    // spans two 30-day windows, and every byte should still match.
    let wiped = DispatchSemaphore(value: 0)
    let snapshot = try HistoryFile.export(source, to: file, from: first, through: clock) { count in
      guard count == 1 else { return }
      DispatchQueue.global(qos: .userInitiated).async {
        do { try source.wipe() } catch { preconditionFailure("Concurrent wipe failed") }
        wiped.signal()
      }
      precondition(wiped.wait(timeout: .now() + 5) == .success, "Export held the live store lock")
    }
    let afterWipe = try source.rows(hours: 720)
    let afterWipeFile = try Data(contentsOf: file)
    precondition(afterWipe.isEmpty && snapshot == full && afterWipeFile == data)
    // Cross the 64 KiB read boundary in the middle of a sample.
    let many = History(directory: base.appendingPathComponent("many"), clock: { clock })
    _ = try many.importSamples { add in
      for index in 0..<1600 {
        try add(.init(at: clock - (1599 - index) * 60, values: ["ram": 2.37, "cpu": 7.25]))
      }
    }
    let bulk = try HistoryFile.export(many, to: file, from: clock - 1600 * 60, through: clock)
    let bulkPreview = try HistoryFile.read(file)
    precondition(bulk.count == 1600 && bulk == bulkPreview)
    print("Hardware JSON Lines snapshot export, concurrent wipe, bounds, preview, tamper rollback and merge passed")
  }
}
#endif
