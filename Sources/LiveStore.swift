import Darwin
import Foundation

// One ordered list drives both the detail graph and the history query.
private let chartColumns = ["at"] + Widget.allCases.map(\.route) + ["upload", "gpu_temp_c", "fan2_rpm"]

func number(_ row: Fields, _ key: String) -> Double? {
  guard let n = row[key] as? NSNumber, n.doubleValue.isFinite else { return nil }
  return n.doubleValue
}

struct LiveHistory {
  private(set) var rows = [[Any]]()
  mutating func append(_ data: Fields) {
    guard let stamp = data["at"] as? Int else { return }
    if let previous = rows.last?.first as? Int, !(0...10).contains(stamp - previous) {
      rows.removeAll(keepingCapacity: true)
    }
    rows.append(
      chartColumns.map { key -> Any in
        if key == "at" { return data["at"] ?? NSNull() }
        guard let n = number(data, key) else { return NSNull() }
        return (n * 10000).rounded() / 10000
      })
    if rows.count > 120 { rows.removeFirst(rows.count - 120) }
  }
}
func savePrivate(_ value: Any, to url: URL) throws {
  let data = try JSONSerialization.data(withJSONObject: value)
  try data.write(to: url, options: .atomic)
}

// The native hardware helper uses its own IOKit connection. Run at low cadence
// on a separate queue. A missing helper never blocks the 2s CPU sampler.
private func readSensors(_ probe: SensorProbe) -> Fields {
  guard let path = Bundle.main.url(forAuxiliaryExecutable: "ops-sensors") else { return [:] }
  guard let data = probe.capture(path) else { return [:] }
  var result: Fields = sensorReadings(data)
  guard !result.isEmpty else { return [:] }
  result["sensors_at"] = Int(Date().timeIntervalSince1970)
  return result
}

final class LiveStore {
  private let queue = DispatchQueue(label: "ops.live.sampler", qos: .utility)
  private let sensorQueue = DispatchQueue(label: "ops.live.sensors", qos: .utility)
  private let sensorProbe = SensorProbe()
  private let source = Sampler()
  private var sensors = Fields(), history = LiveHistory()
  private var timer: DispatchSourceTimer?, sensorTimer: DispatchSourceTimer?
  // Menu demand belongs to the main queue. Only the serial sampler queue
  // touches Sampler, including its process baseline and cached display names.
  private var requestedSession: UUID?
  func setProcessDemand(_ enabled: Bool) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard enabled != (requestedSession != nil) else { return }
    let session = enabled ? UUID() : nil
    requestedSession = session
    queue.async { [weak self] in self?.source.processSession = session }
  }

  static func withoutRankings(_ row: Fields) -> Fields {
    guard row["top_cpu"] != nil || row["top_ram"] != nil else { return row }
    var filtered = row
    filtered["top_cpu"] = nil
    filtered["top_ram"] = nil
    return filtered
  }

  func start(receive: @escaping (Fields) -> Void) {
    let sensorTimer = DispatchSource.makeTimerSource(queue: sensorQueue)
    sensorTimer.schedule(deadline: .now(), repeating: 5, leeway: .seconds(1))
    sensorTimer.setEventHandler { [weak self] in
      guard let self else { return }
      let update = readSensors(sensorProbe)
      queue.async { [weak self] in self?.sensors = update }
    }
    self.sensorTimer = sensorTimer
    sensorTimer.resume()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: 2, leeway: .milliseconds(175))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      autoreleasepool {
        var data = self.source.read()
        if (0..<15).contains(Date().timeIntervalSince1970 - (number(self.sensors, "sensors_at") ?? 0)) {
          data.merge(self.sensors) { $1 }
        }
        self.history.append(data)
        data["history"] = self.history.rows
        // The live buffer, including process names, stays in memory.
        var stored = data
        stored["ram_adjusted"] = data["ram"]
        stored["ram"] = data["ram_legacy"]
        stored["disk_available"] = data["disk_reclaimable"] == nil ? nil : data["free"]
        stored["free"] = data["disk_raw_free"]
        if let legacy = number(stored, "ram"), let total = number(stored, "total"), total > 0 {
          stored["ram_pct"] = legacy * 100 / total
        }
        if let raw = number(stored, "free"), let disk = number(stored, "disk"), disk > 0 {
          stored["disk_used"] = 100 * (1 - raw / disk)
        }
        data["recorded"] = History.shared.record(stored)
        let sample = data
        let session = self.source.processSession
        DispatchQueue.main.async { [weak self] in
          // A close and reopen can race a sample already in flight.
          let current = session != nil && session == self?.requestedSession
          receive(current ? sample : LiveStore.withoutRankings(sample))
        }
      }
    }
    self.timer = timer
    timer.resume()
  }
}
