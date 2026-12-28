import Darwin
import Foundation

func sensorReadings(_ data: Data) -> [String: Double] {
  guard let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
  let ranges: [String: ClosedRange<Double>] = [
    "cpu_temp_c": 0...125, "gpu_temp_c": 0...125, "battery_temp_c": 0...125, "ssd_temp_c": 0...125,
    "fan1_rpm": 0...15_000, "fan2_rpm": 0...15_000, "fan_count": 0...8,
    "battery_health_pct": 0...100, "battery_cycle_count": 0...Double(Int32.max),
    "ssd_life_remaining_pct": 0...100, "ssd_media_errors": 0...Double(Int64.max),
  ]
  var result = [String: Double]()
  for (key, range) in ranges {
    guard let value = row[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
      range.contains(value.doubleValue)
    else { continue }
    result[key] = value.doubleValue
  }
  return result
}

/// Owned by the serial sensor queue. Retain an unreaped child after a cleanup
/// deadline so subsequent polls cannot pile up helpers in a stalled kernel.
final class SensorProbe {
  private enum Status {
    case running, exited(Int32), unavailable
  }

  private var child: pid_t?
  private let tick: useconds_t = 10_000

  func capture(
    _ executable: URL, timeout: Duration = .seconds(3), limit: Int = 16 * 1024
  ) -> Data? {
    guard timeout > .zero, limit > 0 else { return nil }
    if child != nil {
      _ = status()
      guard child == nil else { return nil }
    }
    var fds = [Int32](repeating: -1, count: 2)
    guard pipe(&fds) == 0 else { return nil }
    let input = fds[0], output = fds[1]
    defer { close(input) }
    let deadline = ContinuousClock.now + timeout
    guard fds.allSatisfy({ $0 > STDERR_FILENO && fcntl($0, F_SETFD, FD_CLOEXEC) == 0 }),
      fcntl(input, F_SETFL, O_NONBLOCK) == 0,
      let pid = spawn(executable, input: input, output: output)
    else {
      close(output)
      return nil
    }
    child = pid
    // Keep only the reader in the app, so EOF identifies closure of the
    // helper's writer. A lingering writer still cannot extend the deadline.
    close(output)
    defer { stop() }

    var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
    var completed = false, eof = false
    while ContinuousClock.now < deadline {
      if !completed {
        switch status() {
        case .running: break
        case .exited(0): completed = true
        case .exited, .unavailable: return nil
        }
      }
      if !eof {
        let count = Darwin.read(input, &bytes, bytes.count)
        if count > 0 {
          guard count <= limit - data.count else { return nil }
          data.append(contentsOf: bytes.prefix(count))
          continue
        }
        if count == 0 {
          eof = true
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
          return nil
        }
      }
      if completed && eof { return data }
      usleep(tick)
    }
    return nil
  }

  private func spawn(_ executable: URL, input: Int32, output: Int32) -> pid_t? {
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
    defer { posix_spawn_file_actions_destroy(&actions) }
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else { return nil }
    defer { posix_spawnattr_destroy(&attributes) }
    guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
      posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
      posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
      posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
      posix_spawn_file_actions_addclose(&actions, input) == 0,
      posix_spawn_file_actions_addclose(&actions, output) == 0
    else { return nil }

    var pid: pid_t = 0
    return executable.path.withCString { path in
      "LC_ALL=C".withCString { locale in
        var arguments = [UnsafeMutablePointer(mutating: path), nil]
        var environment = [UnsafeMutablePointer(mutating: locale), nil]
        guard posix_spawn(&pid, path, &actions, &attributes, &arguments, &environment) == 0,
          pid > 1
        else { return nil }
        return pid
      }
    }
  }

  private func status() -> Status {
    guard let pid = child else { return .unavailable }
    var code: Int32 = 0
    while true {
      switch waitpid(pid, &code, WNOHANG) {
      case 0: return .running
      case pid:
        child = nil
        return .exited(code)
      default:
        if errno == EINTR { continue }
        if errno == ECHILD { child = nil }
        return .unavailable
      }
    }
  }

  private func stop() {
    // This queue is the sole waiter. An exited but unreaped child still
    // reserves its PID, so no unrelated process can receive these signals.
    guard case .running = status(), let pid = child else { return }
    kill(pid, SIGTERM)
    waitForExit(.milliseconds(200))
    guard case .running = status(), child == pid else { return }
    kill(pid, SIGKILL)
    waitForExit(.milliseconds(300))
  }

  private func waitForExit(_ grace: Duration) {
    let deadline = ContinuousClock.now + grace
    while ContinuousClock.now < deadline {
      guard case .running = status() else { return }
      usleep(tick)
    }
  }
}
