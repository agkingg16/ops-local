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
    let exact = try history.rows(from: first, through: first, keys: ["cpu","unknown","top_ram"])
    precondition(exact.count == 1 && exact[0].count == 2 && exact[0]["cpu"] as? Double == 0)
    let zero = try history.cpuSummary(from: first, through: first)
    precondition(zero.mean == 0 && zero.measured == 1 && zero.samples == 1)
    let before = try history.cpuSummary(from: first - 2, through: first - 1)
    let after = try history.cpuSummary(from: first + 1, through: now)
    for gap in [before, after] {
      precondition(gap.mean == nil && gap.measured == 0 && gap.samples == 0)
    }
    let later = try history.rows(from: first + 1, through: now, keys: ["cpu"])
    precondition(later.isEmpty)
    for (start, end) in [(first + 1, first), (-1, first), (first, now + 1), (now - 31*86400, now)] {
      precondition((try? history.cpuSummary(from: start, through: end)) == nil)
      precondition((try? history.rows(from: start, through: end, keys: ["cpu"])) == nil)
    }
    let dst = try history.rows(from: now - 25 * 3600, through: now, keys: ["ram"])
    precondition(dst.count == 1 && dst[0]["ram"] as? Double == 21)
    print("Exact time windows checked for inclusivity, projection, limits and a 25-hour day")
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
    // The first two samples are a minute apart, 30 days before the latest.
    // The earlier 30-day window includes the first, never the boundary row.
    let currentMonth = try history.chart(hours: 720, keys: ["cpu", "gpu"])
    precondition(currentMonth.earlierEnd == first)
    precondition(currentMonth.windowEnd == now && currentMonth.windowStart == first + 1)
    precondition(currentMonth.previousEnd == first && currentMonth.previous["cpu"]?.count == 1)
    precondition(currentMonth.previous["cpu"]?.mean == 0 && currentMonth.previous["gpu"] == nil)
    let previousMonth = try history.chart(hours: 720, keys: ["cpu"], through: currentMonth.earlierEnd)
    precondition(previousMonth.sampleCount == 1 && previousMonth.latest?["at"] as? Int == first)
    precondition(previousMonth.earlierEnd == nil)
    let currentHour = try history.chart(hours: 1, keys: ["cpu"])
    precondition(currentHour.earlierEnd != nil && currentHour.previous.isEmpty)
    let earlier = try history.chart(hours: 1, keys: ["cpu"], through: currentHour.earlierEnd)
    precondition(earlier.sampleCount == 1 && earlier.earlierEnd == first)
    let oldest = try history.chart(hours: 1, keys: ["cpu"], through: earlier.earlierEnd)
    precondition(oldest.sampleCount == 1 && oldest.earlierEnd == nil)
    precondition(earlier.latest?["cpu"] as? Double == 17)
    for invalidEnd in [-1, now + 1] {
      do {
        _ = try history.chart(hours: 1, keys: ["cpu"], through: invalidEnd)
        preconditionFailure("Invalid page end")
      } catch History.Failure.invalidRange {}
    }
    let settings = liveState.appendingPathComponent("settings.json")
    try Data("{}".utf8).write(to: settings)
    try history.wipe()
    let empty = try history.rows(hours: 720)
    precondition(empty.isEmpty && fs.fileExists(atPath: settings.path))
    now += 2
    precondition(history.record(["at": now, "cpu": 50]))
    let resumed = try history.rows(hours: 1)
    precondition(resumed.count == 1 && resumed[0]["cpu"] as? Double == 50)

    // Use a separate profile. Empty minutes and null sensors never count as zero.
    let folder = liveState.appendingPathComponent("monthly")
    try fs.createDirectory(at: folder, withIntermediateDirectories: false)
    let month = History(directory: folder, clock: { 1_800_005_400 })
    try month.remember(hours: 720)
    precondition(History(directory: folder).preferredHours() == 720)
    precondition(history.preferredHours() == 1)
    do {
      try month.remember(hours: 100)
      preconditionFailure("Unexpected range was persisted")
    } catch History.Failure.invalidRange {}
    precondition(month.preferredHours() == 720)
    precondition(month.record(["at": 1_800_000_000, "cpu": 0]))
    precondition(month.record(["at": 1_800_000_060, "cpu": 90]))
    precondition(month.record(["at": 1_800_001_800, "ram": 8]))
    precondition(month.record(["at": 1_800_003_600, "cpu": 30]))
    precondition(month.record(["at": 1_800_003_660, "cpu": 100]))
    precondition(month.record(["at": 1_800_003_720, "cpu": 80]))
    let split = try month.chart(hours: 1, keys: ["cpu", "ram", "0; DELETE FROM samples;"])
    precondition(split.previous.count == 1 && split.previous["cpu"]?.mean == 45)
    precondition(split.previous["cpu"]?.count == 2 && split.series["cpu"]?.count == 3)
    precondition(split.previous["ram"] == nil && split.series["ram"]?.mean == 8)
    precondition(split.earlierEnd == split.previousEnd)
    let splitPrior = try month.chart(hours: 1, keys: ["cpu"], through: split.previousEnd)
    precondition(splitPrior.series["cpu"]?.mean == 45 && splitPrior.previous["cpu"] == nil)
    precondition(splitPrior.windowEnd == split.windowStart! - 1)
    print("Verified adjacent comparisons, exact zero, sensor gaps and skipped empty pages.")
    let chart = try month.chart(hours: 720, keys: ["cpu", "ram", "unknown"])
    let cpu = chart.series["cpu"]!
    precondition(chart.sampleCount == 6 && chart.minutes == 30)
    precondition(cpu.count == 5 && cpu.minimum == 0 && cpu.maximum == 100 && cpu.mean == 60)
    precondition(cpu.points.count == 2 && cpu.points[0].value == 45)
    precondition(cpu.points[1].count == 3 && cpu.points[1].bucket - cpu.points[0].bucket == 2)
    precondition(chart.latest?["cpu"] as? Double == 80 && chart.latest?["ram"] == nil)
    precondition(chart.series["ram"]?.count == 1 && chart.series["unknown"] == nil)
    precondition(!month.record(["at": 1_800_003_780, "cpu": -1]))
    precondition(!month.record(["at": 1_800_003_840, "cpu": 101]))
    // Older versions accepted these readings. Seed them directly so the
    // summary still has to distinguish invalid data from no samples.
    var old: OpaquePointer?
    precondition(sqlite3_open(folder.appendingPathComponent("history.sqlite3").path, &old) == SQLITE_OK)
    precondition(sqlite3_exec(old, """
      INSERT INTO samples(minute, at, cpu) VALUES
        (1800003780/60,1800003780,-1),(1800003840/60,1800003840,101)
      """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(old)
    let invalidOnly = try month.cpuSummary(from: 1_800_003_780, through: 1_800_003_840)
    precondition(invalidOnly.mean == nil && invalidOnly.measured == 0 && invalidOnly.samples == 2)
    let mixed = try month.cpuSummary(from: 1_800_000_000, through: 1_800_003_840)
    precondition(mixed.mean == 60 && mixed.measured == 5 && mixed.samples == 8)
    // Seed a full month directly. Measure a real chart read, excluding fixture setup.
    let dbPath = folder.appendingPathComponent("history.sqlite3")
    var seed: OpaquePointer?
    precondition(sqlite3_open(dbPath.path, &seed) == SQLITE_OK)
    let seedSQL = """
      WITH RECURSIVE minutes(n) AS (
        VALUES (0) UNION ALL SELECT n+1 FROM minutes WHERE n < 43200
      )
      INSERT OR REPLACE INTO samples
        (minute, "at", cpu, ram_adjusted, disk_available, gpu, download, battery, cpu_temp_c, fan1_rpm)
      SELECT 30000090-n, 1800005400-60*n, n%100, 12, 300, 10, 1, 70, 60, 2500 FROM minutes
      """
    precondition(sqlite3_exec(seed, seedSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(seed)
    let keys = ["cpu", "ram_adjusted", "disk_available", "gpu", "download", "battery", "cpu_temp_c", "fan1_rpm"]
    let started = ContinuousClock.now
    let full = try month.chart(hours: 720, keys: keys)
    let elapsed = started.duration(to: .now)
    precondition(full.sampleCount == 43_201 && full.series.count == 8)
    precondition(full.series.values.allSatisfy { $0.points.count == 1_441 && $0.count == 43_201 })
    precondition(full.latest?["at"] as? Int == 1_800_005_400)
    let week = try month.chart(hours: 168, keys: ["cpu"])
    precondition(week.minutes == 10 && week.sampleCount == 10_081 && week.series["cpu"]?.points.count == 1_009)
    print("Synthetic 30-day SQLite read and aggregation for 43,201 samples × 8 metrics: \(elapsed)")
    let summary = try month.cpuSummary(from: 1_800_005_400 - 720 * 3600, through: 1_800_005_400)
    precondition(summary.samples == 43_201 && summary.measured == 43_201)
    precondition(abs(summary.mean! - full.series["cpu"]!.mean) < 1e-9)
    if CommandLine.arguments.contains("--benchmark") { try benchmarkCPU(month) }
    try month.wipe()
    precondition(month.preferredHours() == 720)
    let preferences = folder.appendingPathComponent("history-range.json")
    try Data("888".utf8).write(to: preferences)
    precondition(month.preferredHours() == 1)
    print("Verified isolated 30-day range, gaps, weighted summaries and bounded chart points.")
    try checkRetention()
    try checkClockDrift()
    try checkImport()
    try checkConcurrentTransfer()
    var info = stat()
    precondition(stat(folder.path, &info) == 0)
    let pinned = URL(fileURLWithPath: "/.vol/\(info.st_dev)/\(info.st_ino)", isDirectory: true)
    let pinnedHistory = History(directory: pinned, clock: { now })
    precondition(pinnedHistory.record(["at": now, "cpu": 35]))
    let pinnedRead = try History(directory: folder, clock: { now }).rows(hours: 1)
    precondition(pinnedRead.count == 1)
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

  // Optional release-build benchmark. Alternate order to reduce warm-cache bias.
  private static func benchmarkCPU(_ history: History) throws {
    let end = 1_800_005_400
    for hours in [24, 168, 720] {
      let start = end - hours * 3600
      var rowsTime = [Duration](), summaryTime = [Duration]()
      for iteration in 0..<12 {
        for baseline in [iteration.isMultiple(of: 2), !iteration.isMultiple(of: 2)] {
          let began = ContinuousClock.now
          if baseline {
            let rows = try history.rows(from: start, through: end, keys: ["cpu"])
            let values = rows.compactMap { ($0["cpu"] as? NSNumber)?.doubleValue }
              .filter { $0.isFinite && $0 >= 0 && $0 <= 100 }
            let average = values.reduce(0, +) / Double(values.count)
            precondition(values.count == hours * 60 + 1 && average.isFinite)
            if iteration > 0 { rowsTime.append(began.duration(to: .now)) }
          } else {
            let result = try history.cpuSummary(from: start, through: end)
            precondition(result.measured == hours * 60 + 1 && result.mean != nil)
            if iteration > 0 { summaryTime.append(began.duration(to: .now)) }
          }
        }
      }
      print("CPU \(hours)h median of 11, rows \(rowsTime.sorted()[5]), SQL \(summaryTime.sorted()[5])")
    }
  }

  private static func checkRetention() throws {
    let folder = liveState.appendingPathComponent("retention")
    let base = 1_800_000_030, day = 86_400
    var now = base, ticks = 543_210
    func openHistory() -> History {
      History(directory: folder, monotonic: { ticks }, clock: { now })
    }
    let h = openHistory()
    let defaults = try h.retentionDays()
    precondition(defaults == 0)
    var db: OpaquePointer?
    precondition(sqlite3_open(folder.appendingPathComponent("history.sqlite3").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func run(_ sql: String) {
      precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    func count(before end: Int) -> Int {
      var stmt: OpaquePointer?
      precondition(sqlite3_prepare_v2(db, "SELECT count(*) FROM samples WHERE at < \(end)", -1, &stmt, nil) == SQLITE_OK)
      defer { sqlite3_finalize(stmt) }
      precondition(sqlite3_step(stmt) == SQLITE_ROW)
      return Int(sqlite3_column_int64(stmt, 0))
    }
    let boundary = base - 30 * day
    run("""
      DROP TABLE hardware_retention;
      WITH RECURSIVE seq(n) AS (VALUES (0) UNION ALL SELECT n+1 FROM seq WHERE n < 1441)
      INSERT INTO samples(minute, at, cpu)
      SELECT \(boundary / 60)-n, \(boundary)-60*n, 42 FROM seq
      """)
    precondition(h.record(["at": base-60, "cpu": 10]))
    precondition(count(before: boundary) == 1441)
    for days in [365, 90, 30] {
      try h.setRetention(days: days)
      let persisted = try openHistory().retentionDays()
      precondition(persisted == days)
    }
    for days in [-1, 1, 31, Int.max] {
      do { try h.setRetention(days: days); preconditionFailure("Bad retention") }
      catch History.Failure.invalidRetention {}
    }
    let other = try History(directory: liveState).retentionDays()
    precondition(other == 0)
    precondition(h.record(["at": base-120, "cpu": 5]))
    precondition(count(before: boundary) == 1441)
    // Force failure after expiry has run. Both insertion and deletion must roll back.
    run("CREATE TRIGGER reject BEFORE INSERT ON hardware_retention BEGIN SELECT RAISE(ABORT,'fixture'); END")
    precondition(!h.record(["at": now, "cpu": 50]))
    precondition(count(before: boundary) == 1441 && count(before: base+1) == 1444)
    run("DROP TRIGGER reject")
    precondition(h.record(["at": now, "cpu": 50]))
    precondition(count(before: boundary) == 1 && count(before: boundary+1) == 2)
    precondition(openHistory().record(["at": now, "cpu": 70]))
    precondition(count(before: boundary) == 1) // no-op upsert
    // A forward jump could exceed uptime on a recently booted machine.
    // It must not be mistaken for a reboot even after five stable minutes.
    now = base + 7 * day - 600
    ticks += 60
    precondition(h.record(["at": now, "cpu": 1]))
    now += 300
    ticks += 300
    precondition(h.record(["at": now, "cpu": 1]))
    precondition(count(before: boundary) == 1)
    now += 365 * day
    ticks += 60
    precondition(h.record(["at": now, "cpu": 1]))
    let jumped = try openHistory().retentionPaused()
    precondition(jumped && count(before: boundary) == 1)
    now = base - 180
    precondition(h.record(["at": now, "cpu": 1]))
    let rolledBack = try h.retentionPaused()
    precondition(rolledBack && count(before: boundary) == 1)
    now = base + 3600
    ticks = 10
    let reboot = openHistory()
    precondition(reboot.record(["at": now, "cpu": 1]))
    precondition(count(before: boundary) == 1)
    now += 300
    ticks += 300
    precondition(reboot.record(["at": now, "cpu": 1]))
    let paused = try reboot.retentionPaused()
    precondition(!paused && count(before: boundary+1) == 0)
    try reboot.setRetention(days: 0)
    now += 400 * day
    ticks += 400 * day
    precondition(reboot.record(["at": now, "cpu": 1]))
    precondition(count(before: base+1) > 0)
    let disabled = try openHistory().retentionDays()
    precondition(disabled == 0)
    print("Verified opt-in expiry, upgrade, isolation, bounded atomic cleanup, clock jumps and reboot recovery.")
  }

  private static func checkImport() throws {
    typealias Row = History.ImportRow
    let folder = liveState.appendingPathComponent("imports")
    let base = 1_800_000_030
    var now = base
    let h = History(directory: folder, monotonic: { 100 }, clock: { now })
    let boundary = base - 30 * 86400
    precondition(h.record(["at": base - 60, "cpu": 11]))
    try h.setRetention(days: 30)
    let rows = [
      Row(at: boundary - 60, values: ["ram": 9]),
      Row(at: boundary, values: ["cpu": 0, "ram": 8]),
      Row(at: base - 59, values: ["cpu": 99]),
      Row(at: base, values: ["gpu": 30]),
    ]
    let counts = try h.importSamples { add in try rows.forEach(add) }
    precondition(counts == (2, 1, 1))
    let again = try h.importSamples { add in try rows.forEach(add) }
    precondition(again == (0, 3, 1))
    func verify() throws {
      let result = try h.rows(from: boundary - 60, through: base, keys: History.transferMetrics)
      precondition(result.count == 3)
      precondition(result[0]["at"] as? Int == boundary && result[0]["cpu"] as? Double == 0)
      precondition(result[1]["cpu"] as? Double == 11 && result[1]["at"] as? Int == base - 60)
      precondition(result[2]["gpu"] as? Double == 30 && result[2].count == 2)
    }
    try verify()
    let valid = Row(at: base - 300, values: ["cpu": 45])
    for invalid in [
      Row(at: base + 1, values: ["cpu": 1]), Row(at: 0, values: ["ram": 2]),
      Row(at: base - 299, values: ["cpu": 42]), Row(at: base - 360, values: ["cpu": 4]),
      Row(at: base - 180, values: [:]), Row(at: base - 180, values: ["pid": 1]),
      Row(at: base - 180, values: ["cpu": 101]), Row(at: base - 180, values: ["fan_count": 1.1]),
      Row(at: base - 180, values: ["cpu": .nan]), Row(at: base - 180, values: ["ram": .infinity]),
      Row(at: base - 180, values: ["read": -1]),
    ] {
      do {
        _ = try h.importSamples { add in try add(valid); try? add(invalid) }
        preconditionFailure("A caught row error allowed a partial import")
      } catch History.Failure.invalidImport {}
      try verify()
    }
    enum Changed: Error { case archive }
    do {
      _ = try h.importSamples { add in try add(valid); throw Changed.archive }
      preconditionFailure("Stream verification failure did not roll back")
    } catch Changed.archive {}
    try verify()
    var db: OpaquePointer?
    precondition(sqlite3_open(folder.appendingPathComponent("history.sqlite3").path, &db) == SQLITE_OK)
    let trigger = "CREATE TRIGGER fail BEFORE INSERT ON samples WHEN NEW.at = \(base - 180) BEGIN SELECT RAISE(ABORT,'fixture'); END"
    precondition(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    do {
      _ = try h.importSamples { add in
        try add(valid)
        try add(Row(at: base - 180, values: ["cpu": 33]))
      }
      preconditionFailure("SQLite failure did not roll back")
    } catch History.Failure.storage {}
    try verify()
    now += 3600
    do {
      _ = try h.importSamples { add in try add(valid) }
      preconditionFailure("Import allowed during retention clock anomaly")
    } catch History.Failure.importPaused {}
    try h.setRetention(days: 0)
    let older = try h.importSamples { add in try add(rows[0]) }
    precondition(older == (1, 0, 0))
    print("Verified streamed import, no overwrites, retention, validation and rollback.")
  }

  private static func checkClockDrift() throws {
    var now = 1_800_000_000, ticks = 400_000
    let h = History(directory: liveState.appendingPathComponent("drift"),
      monotonic: { ticks }, clock: { now })
    try h.setRetention(days: 30)
    precondition(h.record(["at": now, "cpu": 17]))
    now += 180
    ticks += 180
    precondition(h.record(["at": now, "cpu": 42]))
    now -= 170
    ticks += 60
    precondition(h.record(["at": now, "cpu": 55]))
    let first = try h.rows(hours: 1)
    precondition(first.first?["cpu"] as? Double == 17)
    try h.wipe()
    try h.setRetention(days: 30)
    let epoch = now
    precondition(h.record(["at": now, "cpu": 10]))
    now += 30 * 86400 - 1200
    ticks += 30 * 86400 - 1200
    precondition(h.record(["at": now, "cpu": 20]))
    for _ in 0..<8 {
      now += 170
      ticks += 60
      precondition(h.record(["at": now, "cpu": 30]))
    }
    let paused = try h.retentionPaused()
    let retained = try h.rows(from: epoch, through: epoch, keys: ["cpu"])
    precondition(paused && retained.count == 1)
    print("Verified rollback collision protection and cumulative clock drift.")
  }

  private static func checkConcurrentTransfer() throws {
    let base = 1_800_000_030
    let h = History(directory: liveState.appendingPathComponent("concurrent"), clock: { base })
    let done = DispatchSemaphore(value: 0)
    let result = try h.importSamples { add in
      try add(.init(at: base - 31 * 86400, values: ["cpu": 42]))
      try add(.init(at: base - 60, values: ["cpu": 13]))
      DispatchQueue.global().async {
        precondition(h.record(["at": base - 61, "cpu": 8]))
        try! h.setRetention(days: 30)
        done.signal()
      }
      precondition(done.wait(timeout: .now() + 3) == .success, "Import blocked recording")
      try add(.init(at: base, values: ["gpu": 90]))
    }
    precondition(result == (1, 1, 1))
    var snapshot: [History.ImportRow] = []
    try h.exportSamples(from: base - 61, through: base) { row in
      if snapshot.isEmpty {
        DispatchQueue.global().async {
          try! h.wipe()
          done.signal()
        }
        precondition(done.wait(timeout: .now() + 3) == .success, "Export blocked wipe")
      }
      snapshot.append(row)
    }
    precondition(snapshot.count == 2 && snapshot[0].at == base - 61 && snapshot[1].at == base)
    precondition(snapshot[0].values == ["cpu": 8] && snapshot[1].values == ["gpu": 90])
    let cleared = try h.rows(hours: 1)
    precondition(cleared.isEmpty)
    let preview = h.importGeneration
    do {
      _ = try h.importSamples(generation: preview) { add in
        try add(.init(at: base - 60, values: ["cpu": 13]))
        DispatchQueue.global().async {
          try! h.wipe()
          precondition(h.record(["at": base, "cpu": 17]))
          done.signal()
        }
        precondition(done.wait(timeout: .now() + 3) == .success)
      }
      preconditionFailure("Concurrent clear allowed a staged import")
    } catch History.Failure.importCleared {}
    let retained = try h.rows(hours: 1)
    precondition(retained.count == 1 && retained.first?["cpu"] as? Double == 17)
    do {
      _ = try h.importSamples(generation: preview) { _ in preconditionFailure("Read stale preview") }
      preconditionFailure("Queued import survived clear")
    } catch History.Failure.importCleared {}
    let fresh = try h.importSamples(generation: h.importGeneration) { add in
      try add(.init(at: base - 60, values: ["cpu": 13]))
    }
    precondition(fresh.inserted == 1)
    print("Verified transfer snapshot isolation, retention, clear during staging and stale preview rejection.")
  }
}
