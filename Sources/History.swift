import Darwin
import Foundation
import SQLite3

/// Per-install snapshots. No application names, process IDs, hardware IDs or
/// arbitrary JSON enter SQLite. Public entry points serialize access off-main.
final class History: @unchecked Sendable {
  static let shared = History(directory: liveState)
  // Do not merge the original active-memory and raw-free estimates into
  // the cache-adjusted usage series. Older rows retain their original values.
  private static let capacityFields = ["ram_adjusted", "disk_available", "disk_reclaimable"]
  private static let metrics =
    [
      "cpu", "user", "system", "load", "cores", "uptime",
      "total", "ram", "ram_pct", "wired", "compressed", "swap", "swap_total",
      "disk", "free", "disk_used", "read", "write", "download", "upload", "gpu",
      "battery", "cpu_temp_c", "gpu_temp_c", "battery_temp_c", "ssd_temp_c",
      "fan1_rpm", "fan2_rpm", "fan_count", "battery_health_pct",
      "battery_cycle_count", "ssd_life_remaining_pct", "ssd_media_errors",
    ] + capacityFields
  private static let minutes = 30 * 24 * 60
  private let directory: URL
  private let clock: () -> Int
  private let lock = NSLock()
  // A preview can wait on screen, then queue behind a clear. Capture its
  // generation without blocking the UI on a chart query or database write.
  private let generationLock = NSLock()
  private var generation = UUID()
  var importGeneration: UUID { generationLock.withLock { generation } }

  private var lastMinute: Int?
  private var lastCount = 0
  private var saveFailed = false

  private let monotonic: () -> Int

  init(directory: URL,
       monotonic: @escaping () -> Int = { Int(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000_000) },
       clock: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }) {
    self.directory = directory
    self.clock = clock
    self.monotonic = monotonic
  }

  enum Failure: LocalizedError {
    case invalidRange, invalidRetention, invalidImport, importCleared, importPaused, storage, unavailable
    var errorDescription: String? {
      switch self {
      case .invalidRange: return "Choose a range between one hour and 30 days."
      case .invalidRetention: return "Choose unlimited history or 30, 90 or 365 days."
      case .invalidImport: return "Invalid hardware archive. No samples were imported."
      case .importCleared: return "History was cleared. Preview the file again before importing."
      case .importPaused: return "Check the clock and retention setting before importing."
      case .storage: return "Couldn’t access the private history database."
      case .unavailable: return "History could not be saved. Live readings are still available."
      }
    }
  }

  // A missing policy means unlimited history, including upgrades from earlier builds.
  static let retentionOptions = [0, 30, 90, 365]
  private struct Policy {
    let days: Int
    let wall: Int
    let uptime: Int

    func stable(now: Int, ticks: Int) -> Bool {
      now >= wall && ticks >= uptime && abs((now - wall) - (ticks - uptime)) <= 120
    }
  }

  private var restartCandidate: Policy?

  func retentionDays() throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    return try database { try policy($0)?.days ?? 0 }
  }

  func retentionPaused() throws -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return try database { db in
      guard let saved = try policy(db) else { return false }
      return !saved.stable(now: clock(), ticks: monotonic())
    }
  }

  // Confirmation is handled by the settings UI. No samples are removed here.
  func setRetention(days: Int) throws {
    guard Self.retentionOptions.contains(days) else { throw Failure.invalidRetention }
    lock.lock()
    defer { lock.unlock() }
    try database { db in
      if days == 0 {
        try execute("DELETE FROM hardware_retention", db)
      } else {
        try savePolicy(Policy(days: days, wall: clock(), uptime: monotonic()), db)
      }
    }
    restartCandidate = nil
  }

  private func policy(_ db: OpaquePointer) throws -> Policy? {
    try statement("SELECT days, wall, uptime FROM hardware_retention WHERE id = 1", db) { stmt in
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return nil
      case SQLITE_ROW:
        let days = Int(sqlite3_column_int64(stmt, 0))
        let wall = Int(sqlite3_column_int64(stmt, 1))
        let uptime = Int(sqlite3_column_int64(stmt, 2))
        guard days > 0, Self.retentionOptions.contains(days), wall > 0, uptime >= 0 else {
          throw Failure.storage
        }
        return Policy(days: days, wall: wall, uptime: uptime)
      default: throw Failure.storage
      }
    }
  }

  private func savePolicy(_ value: Policy, _ db: OpaquePointer) throws {
    try statement("INSERT OR REPLACE INTO hardware_retention (id,days,wall,uptime) VALUES (1,?,?,?)", db) { stmt in
      sqlite3_bind_int64(stmt, 1, Int64(value.days))
      sqlite3_bind_int64(stmt, 2, Int64(value.wall))
      sqlite3_bind_int64(stmt, 3, Int64(value.uptime))
      guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
    }
  }

  private func expire(_ db: OpaquePointer, saved: Policy, now: Int, ticks: Int) throws {
    var current = Policy(days: saved.days, wall: now, uptime: ticks)
    if saved.stable(now: now, ticks: ticks) {
      // Never advance the expiry cutoff faster than elapsed monotonic time.
      // Repeated small clock gains must accumulate against this trusted anchor.
      let gain = max(0, (now - saved.wall) - (ticks - saved.uptime))
      current = Policy(days: saved.days, wall: now - gain, uptime: ticks)
    } else {
      // After a normal reboot the new uptime fits inside the wall-clock gap.
      // Require five stable minutes. Rollback and larger unexplained jumps
      // leave the trusted anchor untouched until correction or confirmation.
      guard now >= saved.wall, now - saved.wall <= 7 * 86400, ticks <= now - saved.wall else {
        restartCandidate = nil
        return
      }
      guard let candidate = restartCandidate, candidate.stable(now: now, ticks: ticks) else {
        // A forward jump during the same boot cannot reset uptime.
        restartCandidate = ticks < saved.uptime ? current : nil
        return
      }
      guard ticks - candidate.uptime >= 300 else { return }
    }
    restartCandidate = nil
    let cutoff = current.wall - saved.days * 86400
    try statement("""
      DELETE FROM samples WHERE minute IN (
        SELECT minute FROM samples WHERE minute <= ? AND "at" < ?
        ORDER BY minute LIMIT 1440
      )
      """, db) { stmt in
      sqlite3_bind_int64(stmt, 1, Int64(cutoff / 60))
      sqlite3_bind_int64(stmt, 2, Int64(cutoff))
      guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
    }
    try savePolicy(current, db)
  }

  static var transferMetrics: [String] { metrics }
  static let importLimit = 365 * 1440 + 1
  private static let metricSlots = Dictionary(uniqueKeysWithValues:
    metrics.enumerated().map { ($0.element, Int32($0.offset + 3)) })

  struct ImportRow: Codable, Sendable {
    let at: Int
    let values: [String: Double]
  }

  static func validateImportRow(_ row: ImportRow, now: Int) throws {
    guard row.at > 0, row.at <= now, !row.values.isEmpty, row.values.count <= metrics.count else {
      throw Failure.invalidImport
    }
    for (key, value) in row.values {
      guard validReading(value, key: key, at: row.at) else { throw Failure.invalidImport }
    }
  }

  static func validReading(_ value: Double, key: String, at: Int) -> Bool {
    guard metricSlots[key] != nil, value.isFinite, value >= 0 else { return false }
    switch key {
    case "cpu", "user", "system", "gpu", "battery", "battery_health_pct",
         "ram_pct", "disk_used", "ssd_life_remaining_pct":
      return value <= 100
    case "cpu_temp_c", "gpu_temp_c", "battery_temp_c", "ssd_temp_c":
      return value <= 125
    case "fan1_rpm", "fan2_rpm": return value <= 15_000
    case "fan_count": return value <= 8 && value.rounded() == value
    case "battery_cycle_count": return value <= Double(Int32.max) && value.rounded() == value
    case "cores": return value >= 1 && value <= Double(Int32.max) && value.rounded() == value
    case "uptime": return value <= Double(at) && value.rounded() == value
    case "ssd_media_errors": return value <= Double(Int64.max) && value.rounded() == value
    default: return value < 9_007_199_254_740_992
    }
  }

  // The caller holds the History lock, but the transfer callbacks use only a
  // connection-private SQLite TEMP table. No external I/O holds a live transaction.
  private func withoutHistoryLock(_ work: () throws -> Void) rethrows {
    lock.unlock()
    defer { lock.lock() }
    try work()
  }

  private static let transferColumns = (["minute", "at"] + metrics).map(quoted).joined(separator: ",")
  private static let stageSQL = """
    CREATE TEMP TABLE staged (
      minute INTEGER PRIMARY KEY, "at" INTEGER NOT NULL,
      \(metrics.map { quoted($0) + " REAL" }.joined(separator: ","))
    ) STRICT
    """

  /// Materialize just the requested period in one statement before external writes.
  func exportSamples(from: Int, through: Int, visit: (ImportRow) throws -> Void) throws {
    lock.lock()
    defer { lock.unlock() }
    guard from >= 0, through >= from, through <= clock(), through - from < 365 * 86400
    else { throw Failure.invalidRange }
    try database { db in
      try execute(Self.stageSQL, db)
      try statement("""
        INSERT INTO temp.staged SELECT \(Self.transferColumns) FROM samples
        WHERE minute BETWEEN ? AND ? AND "at" BETWEEN ? AND ?
        """, db) { stmt in
        sqlite3_bind_int64(stmt, 1, Int64(from / 60))
        sqlite3_bind_int64(stmt, 2, Int64(through / 60))
        sqlite3_bind_int64(stmt, 3, Int64(from))
        sqlite3_bind_int64(stmt, 4, Int64(through))
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
      }
      try withoutHistoryLock {
        try statement("SELECT * FROM temp.staged ORDER BY minute", db) { stmt in
          while true {
            try Task.checkCancellation()
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
              var values = [String: Double]()
              for (i, key) in Self.metrics.enumerated() {
                let slot = Int32(i + 2)
                if sqlite3_column_type(stmt, slot) != SQLITE_NULL {
                  values[key] = sqlite3_column_double(stmt, slot)
                }
              }
              try visit(ImportRow(at: Int(sqlite3_column_int64(stmt, 1)), values: values))
            default: throw Failure.storage
            }
          }
        }
      }
    }
  }

  /// Verify the entire stream in staging. Recheck retention and collisions inside
  /// the final transaction so live samples received during preview always win.
  func importSamples(generation expected: UUID? = nil, _ stream: (_ add: (ImportRow) throws -> Void) throws -> Void) throws
    -> (inserted: Int, existing: Int, expired: Int) {
    lock.lock()
    defer { lock.unlock() }
    let snapshot = importGeneration
    guard expected == nil || expected == snapshot else { throw Failure.importCleared }
    return try database { db in
      try execute(Self.stageSQL, db)
      let start = clock()
      var total = 0, latest = 0
      var failed = false
      try withoutHistoryLock {
        try statement("INSERT INTO temp.staged VALUES (\(Self.slots))", db) { stmt in
          try stream { row in
            // A caught row error must still prevent a partial archive from committing.
            guard !failed else { throw Failure.invalidImport }
            failed = true
            try Task.checkCancellation()
            try Self.validateImportRow(row, now: start)
            let minute = row.at / 60
            guard total < Self.importLimit, total == 0 || minute > latest / 60 else {
              throw Failure.invalidImport
            }
            guard sqlite3_reset(stmt) == SQLITE_OK, sqlite3_clear_bindings(stmt) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 1, Int64(minute)) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 2, Int64(row.at)) == SQLITE_OK else { throw Failure.storage }
            for (key, value) in row.values {
              guard let slot = Self.metricSlots[key], sqlite3_bind_double(stmt, slot, value) == SQLITE_OK
              else { throw Failure.storage }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
            latest = row.at
            total += 1
            failed = false
          }
        }
      }
      try Task.checkCancellation()
      let now = clock()
      // The history lock is held again and stays held through COMMIT.
      // A clear during staging takes precedence over this older import.
      guard snapshot == importGeneration else { throw Failure.importCleared }
      guard total > 0, !failed, latest <= now else { throw Failure.invalidImport }
      try execute("BEGIN IMMEDIATE", db)
      var cutoff = 0, expired = 0
      if let saved = try policy(db) {
        guard saved.stable(now: now, ticks: monotonic()) else { throw Failure.importPaused }
        cutoff = now - saved.days * 86400
        try statement("SELECT count(*) FROM temp.staged WHERE minute <= ? AND \"at\" < ?", db) { stmt in
          sqlite3_bind_int64(stmt, 1, Int64(cutoff / 60))
          sqlite3_bind_int64(stmt, 2, Int64(cutoff))
          guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.storage }
          expired = Int(sqlite3_column_int64(stmt, 0))
        }
      }
      try statement("""
        INSERT INTO samples (\(Self.transferColumns))
        SELECT * FROM temp.staged WHERE minute >= ? AND "at" >= ?
        ON CONFLICT(minute) DO NOTHING
        """, db) { stmt in
        sqlite3_bind_int64(stmt, 1, Int64(cutoff / 60))
        sqlite3_bind_int64(stmt, 2, Int64(cutoff))
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
      }
      let inserted = Int(sqlite3_changes(db))
      try Task.checkCancellation()
      try execute("COMMIT", db)
      return (inserted, total - inserted - expired, expired)
    }
  }

  /// The initial reading may lack rate deltas or sensor data. Allow a more
  /// complete sample to replace it without writing every two seconds.
  @discardableResult
  func record(_ sample: Fields) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard let at = sample["at"] as? Int, at > 0 else { return false }
    let now = clock()
    let minute = at / 60
    let oldest = now / 60 - Self.minutes + 1
    guard minute >= oldest, at - 1 <= now else { return false }
    let values = Self.metrics.map { key -> Double? in
      guard let number = sample[key] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(),
        Self.validReading(number.doubleValue, key: key, at: at)
      else { return nil }
      return number.doubleValue
    }
    let count = values.compactMap { $0 }.count
    guard count > 0 else { return false }
    if minute == lastMinute && count <= lastCount { return true }

    do {
      try database { db in
        try execute("BEGIN IMMEDIATE", db)
        // Closing an uncommitted connection rolls the whole operation back.
        let saved = try policy(db)
        let ticks = monotonic()
        let paused = saved?.stable(now: now, ticks: ticks) == false
        try statement(paused ? Self.insertMissing : Self.upsert, db) { stmt in
          sqlite3_bind_int64(stmt, 1, Int64(minute))
          sqlite3_bind_int64(stmt, 2, Int64(at))
          for (index, value) in values.enumerated() {
            if let value { sqlite3_bind_double(stmt, Int32(index + 3), value) }
            // Unbound parameters default to SQL NULL.
          }
          guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
        }
        if let saved, sqlite3_changes(db) > 0, at <= now, now - at < 60 {
          try expire(db, saved: saved, now: now, ticks: ticks)
        }
        try execute("COMMIT", db)
      }
      lastMinute = minute
      lastCount = count
      saveFailed = false
      return true
    } catch {
      if !saveFailed { fputs("Could not save local hardware history. Will retry.\n", stderr) }
      saveFailed = true
      return false
    }
  }

  // Store a view preference only. All samples retain their original timestamps.
  static let chartHours = [1, 24, 168, 720]
  private var rangeURL: URL { directory.appendingPathComponent("history-range.json") }

  func preferredHours() -> Int {
    guard let props = try? rangeURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
      props.isRegularFile == true, props.isSymbolicLink != true, (props.fileSize ?? 100) < 32,
      let data = try? Data(contentsOf: rangeURL),
      let hours = try? JSONDecoder().decode(Int.self, from: data), Self.chartHours.contains(hours)
    else { return 1 }
    return hours
  }

  func remember(hours: Int) throws {
    guard Self.chartHours.contains(hours) else { throw Failure.invalidRange }
    try JSONEncoder().encode(hours).write(to: rangeURL, options: .atomic)
  }

  struct Point {
    let bucket: Int
    var time: Double
    var value: Double
    var count: Int
  }

  struct Series {
    var points: [Point] = []
    var count = 0
    var minimum = 0.0
    var maximum = 0.0
    var mean = 0.0

    mutating func append(_ value: Double, at: Int, bucket: Int) {
      minimum = count == 0 ? value : min(minimum, value)
      maximum = count == 0 ? value : max(maximum, value)
      count += 1
      mean += (value - mean) / Double(count)
      if var last = points.last, last.bucket == bucket {
        last.count += 1
        last.value += (value - last.value) / Double(last.count)
        last.time += (Double(at) - last.time) / Double(last.count)
        points[points.count - 1] = last
      } else {
        points.append(Point(bucket: bucket, time: Double(at), value: value, count: 1))
      }
    }
  }

  struct Baseline {
    let mean: Double
    let count: Int
  }

  // Aggregate off the main thread. A thirty-day window has up to 43,201
  // rows but only 1,441 plotted points per metric. The latest sample and
  // summary statistics always come from individual observations.
  struct Chart {
    let hours: Int
    // Frozen windows end at a specific second. The latest window follows the clock.
    var through: Int?
    var earlierEnd: Int?
    // Navigation skips empty pages. Comparison must always use the adjacent
    // interval, including when it is empty or a particular sensor is missing.
    var windowEnd: Int?
    var windowStart: Int? { windowEnd.map { $0 - hours * 3600 + (through == nil ? 0 : 1) } }
    var previousEnd: Int? { windowStart.map { $0 - 1 } }
    var previous: [String: Baseline] = [:]
    var latest: Fields?
    var sampleCount = 0
    var series: [String: Series] = [:]
    var minutes: Int { hours == 720 ? 30 : hours == 168 ? 10 : 1 }

    mutating func append(_ row: Fields, at: Int) {
      sampleCount += 1
      latest = row
      let bucket = at / (60 * minutes)
      for (key, raw) in row where key != "at" {
        guard let value = (raw as? NSNumber)?.doubleValue, History.validReading(value, key: key, at: at) else { continue }
        series[key, default: Series()].append(value, at: at, bucket: bucket)
      }
    }
  }

  func chart(hours: Int, keys: [String], through: Int? = nil) throws -> Chart {
    guard Self.chartHours.contains(hours) else { throw Failure.invalidRange }
    var chart = Chart(hours: hours, through: through)
    try eachRow(hours: hours, keys: keys, through: through, onEarlier: { earlier in
      chart.earlierEnd = earlier
    }, onBaseline: { end, baseline in
      chart.windowEnd = end
      chart.previous = baseline
    }) { row, at in
      chart.append(row, at: at)
    }
    return chart
  }

  /// Select only the keys the chart needs. Unknown keys are ignored, never
  /// interpolated into SQL. Each row has its original sample time in seconds.
  func rows(hours: Int, keys: [String]? = nil) throws -> [Fields] {
    var rows = [Fields]()
    try eachRow(hours: hours, keys: keys) { row, _ in rows.append(row) }
    return rows
  }

  /// Keep the Home tile's memory use independent of the number of samples.
  /// Missing or invalid CPU values count toward coverage only. Zero is valid.
  func cpuSummary(from: Int, through: Int) throws -> (mean: Double?, measured: Int, samples: Int) {
    try Self.validateWindow(from: from, through: through)
    lock.lock()
    defer { lock.unlock() }
    guard through <= clock() else { throw Failure.invalidRange }
    return try database { db in
      try statement("""
        SELECT avg(reading), count(reading), count(*) FROM (
          SELECT CASE WHEN cpu BETWEEN 0 AND 100 THEN cpu END AS reading
          FROM samples WHERE minute BETWEEN ? AND ? AND "at" BETWEEN ? AND ?
        )
        """, db) { stmt in
        sqlite3_bind_int64(stmt, 1, Int64(from / 60))
        sqlite3_bind_int64(stmt, 2, Int64(through / 60))
        sqlite3_bind_int64(stmt, 3, Int64(from))
        sqlite3_bind_int64(stmt, 4, Int64(through))
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.storage }
        let measured = Int(sqlite3_column_int64(stmt, 1))
        let mean = measured == 0 ? nil : sqlite3_column_double(stmt, 0)
        return (mean, measured, Int(sqlite3_column_int64(stmt, 2)))
      }
    }
  }

  private static func validateWindow(from: Int, through: Int) throws {
    guard from >= 0, through >= from, through - from < 31 * 86400 else {
      throw Failure.invalidRange
    }
  }

  /// Exact inclusive seconds for date-based timelines and reports.
  /// The caller computes calendar boundaries, including daylight-saving shifts.
  func rows(from: Int, through: Int, keys: [String]) throws -> [Fields] {
    try Self.validateWindow(from: from, through: through)
    var output: [Fields] = []
    try eachRow(hours: 1, keys: keys, through: through, exactStart: from) { row, _ in
      output.append(row)
    }
    return output
  }

  private func eachRow(hours: Int, keys: [String]?, through: Int? = nil,
                       exactStart: Int? = nil,
                       onEarlier: ((Int) -> Void)? = nil,
                       onBaseline: ((Int, [String: Baseline]) -> Void)? = nil,
                       visit: (Fields, Int) -> Void) throws {
    guard (1...720).contains(hours) else { throw Failure.invalidRange }
    let selected = Self.metrics.filter { keys?.contains($0) ?? true }
    let columns = (["at"] + selected).map(Self.quoted).joined(separator: ",")
    let query = """
      SELECT \(columns) FROM samples
      WHERE minute >= ? AND "at" >= ? AND "at" <= ? AND minute <= ? ORDER BY minute
      """
    lock.lock()
    defer { lock.unlock() }
    let now = clock()
    let end = through ?? now
    guard end >= 0, end <= now else { throw Failure.invalidRange }
    let span = hours * 3600
    // Existing current-window queries include both endpoints. Earlier pages
    // exclude the next page's first second, so touching windows never overlap.
    let start = exactStart ?? (end - span + (through == nil ? 0 : 1))
    return try database { db in
      if let onEarlier, start > 0 {
        // Seek by the integer primary key, skipping entirely empty intervals.
        try statement("""
          SELECT "at" FROM samples
          WHERE minute <= ? AND "at" < ? AND "at" >= 0 ORDER BY minute DESC LIMIT 1
          """, db) { stmt in
          sqlite3_bind_int64(stmt, 1, Int64(start / 60))
          sqlite3_bind_int64(stmt, 2, Int64(start))
          switch sqlite3_step(stmt) {
          case SQLITE_ROW:
            let previous = Int(sqlite3_column_int64(stmt, 0))
            let skipped = (start - 1 - previous) / span
            onEarlier(start - 1 - skipped * span)
          case SQLITE_DONE: break
          default: throw Failure.storage
          }
        }
      }
      if let onBaseline {
        var baseline: [String: Baseline] = [:]
        if !selected.isEmpty && start > 0 {
          // Keep comparison memory bounded, even for 30-day views. Each
          // column uses its own non-null samples, never a count of all rows.
          let aggregates = selected.map { name in
            let field = Self.quoted(name)
            return "count(\(field)), avg(\(field))"
          }.joined(separator: ",")
          try statement("""
            SELECT \(aggregates) FROM samples
            WHERE minute BETWEEN ? AND ? AND "at" >= ? AND "at" < ?
            """, db) { stmt in
            let lower = max(0, start - span)
            sqlite3_bind_int64(stmt, 1, Int64(lower / 60))
            sqlite3_bind_int64(stmt, 2, Int64((start - 1) / 60))
            sqlite3_bind_int64(stmt, 3, Int64(lower))
            sqlite3_bind_int64(stmt, 4, Int64(start))
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw Failure.storage }
            for (i, key) in selected.enumerated() {
              let index = Int32(i * 2)
              let count = Int(sqlite3_column_int64(stmt, index))
              let mean = sqlite3_column_double(stmt, index + 1)
              if count > 0, sqlite3_column_type(stmt, index + 1) != SQLITE_NULL, mean.isFinite {
                baseline[key] = Baseline(mean: mean, count: count)
              }
            }
          }
        }
        onBaseline(end, baseline)
      }
      try statement(query, db) { stmt in
        sqlite3_bind_int64(stmt, 1, Int64(start / 60))
        sqlite3_bind_int64(stmt, 2, Int64(start))
        sqlite3_bind_int64(stmt, 3, Int64(end))
        sqlite3_bind_int64(stmt, 4, Int64(end / 60))
        while true {
          switch sqlite3_step(stmt) {
          case SQLITE_ROW:
            let at = Int(sqlite3_column_int64(stmt, 0))
            var row: Fields = ["at": at]
            for (i, name) in selected.enumerated() {
              let index = Int32(i + 1)
              if sqlite3_column_type(stmt, index) != SQLITE_NULL {
                row[name] = sqlite3_column_double(stmt, index)
              }
            }
            visit(row, at)
          case SQLITE_DONE: return
          default: throw Failure.storage
          }
        }
      }
    }
  }

  /// Delete only the samples. Leave app preferences and real-time data alone.
  func wipe() throws {
    lock.lock()
    defer { lock.unlock() }
    try database { db in try execute("DELETE FROM samples", db) }
    generationLock.withLock { generation = UUID() }
    lastMinute = nil
    lastCount = 0
    saveFailed = false
  }

  private static func quoted(_ name: String) -> String { "\"" + name + "\"" }
  private static let schema = """
    CREATE TABLE IF NOT EXISTS samples (
        minute INTEGER PRIMARY KEY,
        "at" INTEGER NOT NULL,
        \(metrics.map { quoted($0) + " REAL" }.joined(separator: ","))
    ) STRICT;
    CREATE TABLE IF NOT EXISTS hardware_retention (
        id INTEGER PRIMARY KEY CHECK(id = 1),
        days INTEGER NOT NULL CHECK(days IN (30,90,365)),
        wall INTEGER NOT NULL CHECK(wall > 0),
        uptime INTEGER NOT NULL CHECK(uptime >= 0)
    ) STRICT
    """
  private static let slots = Array(repeating: "?", count: metrics.count + 2).joined(separator: ",")
  private static let insert = "INSERT INTO samples (\(transferColumns)) VALUES (\(slots))"
  private static let insertMissing = insert + " ON CONFLICT(minute) DO NOTHING"
  private static let upsert: String = {
    let changes = (["at"] + metrics).map(quoted).map { "\($0)=excluded.\($0)" }.joined(separator: ",")
    return """
      \(insert)
      ON CONFLICT(minute) DO UPDATE SET \(changes)
      WHERE excluded."at" > samples."at"
      """
  }()

  private func database<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    // macOS abbreviates /private/var to /var in temporary URLs. Resolve
    // only the parent, since SQLite NOFOLLOW also checks ancestor links.
    let path: String
    if directory.path.hasPrefix("/.vol/") {
      // Preserve a profile pinned by device and inode across directory renames.
      path = directory.appendingPathComponent("history.sqlite3").path
    } else {
      guard let real = realpath(directory.path, nil) else { throw Failure.storage }
      defer { free(real) }
      path = String(cString: real) + "/history.sqlite3"
    }
    // Create with a restrictive mode before SQLite can open a journal.
    let fd = Darwin.open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.storage }
    var info = stat()
    let safe =
      fstat(fd, &info) == 0 && info.st_uid == geteuid() && (info.st_mode & S_IFMT) == S_IFREG
      && info.st_nlink == 1 && (info.st_mode & 0o077 == 0 || fchmod(fd, 0o600) == 0)
    Darwin.close(fd)
    guard safe else { throw Failure.storage }

    var handle: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
    let status = sqlite3_open_v2(path, &handle, flags, nil)
    defer { sqlite3_close(handle) }
    guard status == SQLITE_OK, let db = handle else { throw Failure.storage }
    sqlite3_busy_timeout(db, 500)
    try execute(
      "PRAGMA trusted_schema=OFF; PRAGMA secure_delete=ON; PRAGMA journal_mode=DELETE", db)
    try execute(Self.schema, db)
    var existing = Set<String>()
    try statement("PRAGMA table_info(samples)", db) { stmt in
      while sqlite3_step(stmt) == SQLITE_ROW {
        existing.insert(String(cString: sqlite3_column_text(stmt, 1)))
      }
    }
    for column in Self.capacityFields where !existing.contains(column) {
      try execute("ALTER TABLE samples ADD COLUMN " + Self.quoted(column) + " REAL", db)
    }
    return try body(db)
  }

  private func execute(_ sql: String, _ db: OpaquePointer) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
  }

  private func statement<T>(
    _ sql: String, _ db: OpaquePointer,
    _ body: (OpaquePointer) throws -> T
  ) throws -> T {
    var prepared: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK,
      let stmt = prepared
    else { throw Failure.storage }
    defer { sqlite3_finalize(stmt) }
    return try body(stmt)
  }
}
