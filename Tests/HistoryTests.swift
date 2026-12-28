// Compile this file with Sources/History.swift and -lsqlite3.
// All checks use one temporary root, including failure and wipe exercises.
import Foundation
import SQLite3

typealias Fields = [String: Any]
let liveState = FileManager.default.temporaryDirectory
  .appendingPathComponent("ops-history-check-\(UUID().uuidString)")

@main
enum HistoryTests {
  static func main() throws {
    let fs = FileManager.default
    defer { try? fs.removeItem(at: liveState) }
    var now = 1_800_000_000
    let history = History(directory: liveState, clock: { now })
    let path = liveState.appendingPathComponent("history.sqlite3")
    let invalid: Fields = [
      "at": now, "pid": 42, "cpu_process": "private-app",
      "top_ram": [["name": "private-app"]], "ram": Double.nan,
      "cpu": true, "free": "123", "uptime": Double.infinity,
    ]
    precondition(!history.record(invalid))
    precondition(!fs.fileExists(atPath: path.path))
    var initial = invalid
    initial["ram"] = 20.0
    precondition(history.record(initial))
    let warmup = try history.rows(hours: 1)
    precondition(warmup.count == 1 && warmup[0].count == 2 && warmup[0]["cpu"] == nil)
    now += 2
    precondition(history.record(["at": now, "ram": 21, "cpu": 0.0, "battery": 96, "fan1_rpm": 0]))
    let first = now
    now += 2
    precondition(
      history.record(["at": now, "ram": 44, "cpu": 99, "battery": 96, "fan1_rpm": 2100]))
    let startup = try history.rows(hours: 1)
    precondition(startup.count == 1 && startup[0]["at"] as? Int == first)
    precondition(startup[0]["cpu"] as? Double == 0 && startup[0]["fan1_rpm"] as? Double == 0)
    precondition(startup[0]["ram"] as? Double == 21)
    // Exercise an upgrade from the original schema without rewriting old samples.
    var legacy: OpaquePointer?
    precondition(sqlite3_open(path.path, &legacy) == SQLITE_OK)
    for field in ["ram_adjusted", "disk_available", "disk_reclaimable"] {
      precondition(sqlite3_exec(legacy, "ALTER TABLE samples DROP COLUMN " + field, nil, nil, nil) == SQLITE_OK)
    }
    sqlite3_close(legacy)
    let migrated = try history.rows(hours: 1)
    precondition(migrated[0]["ram"] as? Double == 21 && migrated[0]["ram_adjusted"] == nil)
    let attrs = try fs.attributesOfItem(atPath: path.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let raw = try Data(contentsOf: path)
    precondition(raw.range(of: Data("private-app".utf8)) == nil)
    precondition(raw.range(of: Data("cpu_process".utf8)) == nil)

    now += 60
    precondition(history.record(["at": now, "cpu": 17]))
    let reopened = History(directory: liveState, clock: { now })
    precondition(reopened.record(["at": now - 1, "cpu": 98]))
    let read = try reopened.rows(hours: 1, keys: ["cpu", "ram", "pid", "0; DELETE FROM samples;"])
    precondition(read.count == 2 && read[0]["at"] as? Int == first)
    precondition(read[1]["cpu"] as? Double == 17 && read[1]["ram"] == nil)
    precondition(read[1].count == 2)
    do {
      _ = try history.rows(hours: 721)
      preconditionFailure("out-of-bounds range")
    } catch History.Failure.invalidRange {}

    now += 3600
    let recent = try history.rows(hours: 1)
    precondition(recent.count == 1)
    now = first + 30 * 86400 + 1
    precondition(history.record(["at": now, "gpu": 40]))
    let retained = try history.rows(hours: 720)
    precondition(retained.count == 2 && retained[0]["cpu"] as? Double == 17)
    var db: OpaquePointer?
    precondition(sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    var stmt: OpaquePointer?
    precondition(
      sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM samples", -1, &stmt, nil) == SQLITE_OK)
    precondition(sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 3)
    sqlite3_finalize(stmt)
    sqlite3_close(db)
    let settings = liveState.appendingPathComponent("settings.json")
    try Data("{}".utf8).write(to: settings)
    try history.wipe()
    let empty = try history.rows(hours: 720)
    precondition(empty.isEmpty && fs.fileExists(atPath: settings.path))
    now += 2
    precondition(history.record(["at": now, "cpu": 50]))
    let resumed = try history.rows(hours: 1)
    precondition(resumed.count == 1 && resumed[0]["cpu"] as? Double == 50)

    let bad = History(directory: settings, clock: { now })
    precondition(!bad.record(["at": now, "ram": 1]))
    let symlinkFolder = liveState.appendingPathComponent("symlink")
    try fs.createDirectory(at: symlinkFolder, withIntermediateDirectories: true)
    try fs.createSymbolicLink(
      at: symlinkFolder.appendingPathComponent("history.sqlite3"), withDestinationURL: settings)
    let blocked = History(directory: symlinkFolder, clock: { now })
    do {
      try blocked.wipe()
      preconditionFailure("unexpected symlink success")
    } catch History.Failure.storage {}
    let intact = try Data(contentsOf: settings)
    precondition(intact == Data("{}".utf8))
    print(
      "History checks passed: minute cadence, warmup, privacy, restart, bounded queries, retention, wipe and failures."
    )
  }
}
