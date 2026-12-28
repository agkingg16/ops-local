import Darwin
import Foundation

@main enum SensorProbeChecks {
  static func main() throws {
    umask(0o077)
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(
      "ops-sensor-check-\(UUID().uuidString)", isDirectory: true)
    try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }

    func script(_ fixture: String, _ body: String) throws -> URL {
      let path = root.appendingPathComponent(fixture)
      try ("#!/bin/sh\n" + body + "\n").write(to: path, atomically: true, encoding: .utf8)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
      return path
    }

    let probe = SensorProbe()
    let healthy = try script("healthy", #"echo '{"cpu_temp_c":45,"fan1_rpm":0,"fan_count":false,"fan2_rpm":16000,"unknown":123}'"#)
    let invalid = try script("invalid", "echo malformed")
    let nonzero = try script("nonzero", #"echo '{"cpu_temp_c":45}'; exit 1"#)
    let flooding = try script("flooding", "while :; do echo 12345678901234567890123456789012; done")
    let marker = root.appendingPathComponent("child.pid")
    let markerPath = marker.path.replacingOccurrences(of: "'", with: "'\\''")
    let stalled = try script("stalled", """
      trap '' TERM
      printf '%s\\n' "$$" > '\(markerPath)'
      while :; do :; done
      """)

    func checkHealthy() {
      guard let data = probe.capture(healthy, timeout: .seconds(2)) else { fatalError("Expected a sensor sample") }
      precondition(sensorReadings(data) == ["cpu_temp_c": 45, "fan1_rpm": 0])
    }

    checkHealthy()
    let start = ContinuousClock.now
    precondition(probe.capture(stalled, timeout: .seconds(1)) == nil)
    precondition(ContinuousClock.now - start < .seconds(3))
    let text = try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let pid = pid_t(text), pid > 1 else { fatalError("Expected the launched fixture PID") }
    precondition(kill(pid, 0) == -1 && errno == ESRCH, "The TERM-resistant fixture must exit and be reaped")
    checkHealthy()
    precondition(probe.capture(flooding, timeout: .seconds(2), limit: 128) == nil)
    checkHealthy()
    precondition(probe.capture(nonzero, timeout: .seconds(2)) == nil)
    guard let malformed = probe.capture(invalid, timeout: .seconds(2)) else { fatalError("Expected malformed data") }
    precondition(sensorReadings(malformed).isEmpty)
    precondition(probe.capture(root.appendingPathComponent("missing")) == nil)
    checkHealthy()
    print("Sensor deadline, TERM-resistant cleanup, bounded stdout, reading validation and next-poll recovery passed")
  }
}
