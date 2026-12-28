import Darwin
import Foundation
import IOKit
import IOKit.ps

typealias Fields = [String: Any]
private let mib = 1048576.0
private let gib = 1073741824.0

// One counter per physical device. Any membership change or reset breaks the
// interval, avoiding the appearance of huge bursts across sleep and hot-plug.
struct Counters {
  var data: [UInt64: (UInt64, UInt64)] = [:]
  func rate(from previous: Counters, seconds: Double) -> (Double, Double)? {
    guard !data.isEmpty, data.keys == previous.data.keys, seconds > 0, seconds < 10 else {
      return nil
    }
    var a = 0.0
    var b = 0.0
    for (key, (x, y)) in data {
      guard let old = previous.data[key], x >= old.0, y >= old.1 else { return nil }
      a += Double(x - old.0)
      b += Double(y - old.1)
    }
    return (a / mib / seconds, b / mib / seconds)
  }
}

private func networkBytes() -> Counters {
  var result = Counters()
  var keys: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
  var length = 0
  guard sysctl(&keys, 6, nil, &length, nil, 0) == 0, length > 0 else { return result }
  let raw = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 8)
  defer { raw.deallocate() }
  guard sysctl(&keys, 6, raw, &length, nil, 0) == 0 else { return result }
  var offset = 0
  while offset + 4 <= length {
    let cursor = raw.advanced(by: offset)
    let size = Int(cursor.loadUnaligned(as: UInt16.self))
    guard size > 0, offset + size <= length else { return Counters() }
    if cursor.load(fromByteOffset: 3, as: UInt8.self) == RTM_IFINFO2,
      size >= MemoryLayout<if_msghdr2>.size
    {
      let header = cursor.loadUnaligned(as: if_msghdr2.self)
      var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
      if if_indextoname(UInt32(header.ifm_index), &name) != nil {
        let interface = String(cString: name)
        if interface.hasPrefix("en"), Int(interface.dropFirst(2)) != nil {
          result.data[UInt64(header.ifm_index)] = (
            header.ifm_data.ifi_ibytes, header.ifm_data.ifi_obytes
          )
        }
      }
    }
    offset += size
  }
  return result
}
private func services(_ name: String, _ use: (io_service_t) -> Void) {
  var iterator: io_iterator_t = 0
  guard
    IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name), &iterator)
      == KERN_SUCCESS
  else { return }
  defer { IOObjectRelease(iterator) }
  while true {
    let service = IOIteratorNext(iterator)
    if service == 0 { break }
    use(service)
    IOObjectRelease(service)
  }
}
private func properties(_ service: io_service_t, _ key: String) -> Fields? {
  IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
    .takeRetainedValue() as? Fields
}
private func diskBytes() -> Counters {
  var result = Counters()
  services("IOBlockStorageDriver") { driver in
    var child: io_registry_entry_t = 0
    guard IORegistryEntryGetChildEntry(driver, kIOServicePlane, &child) == KERN_SUCCESS else {
      return
    }
    defer { IOObjectRelease(child) }
    var name = [CChar](repeating: 0, count: 128)
    var key: UInt64 = 0
    guard IORegistryEntryGetName(child, &name) == KERN_SUCCESS,
      String(cString: name).hasPrefix("APPLE SSD "),
      IORegistryEntryGetRegistryEntryID(driver, &key) == KERN_SUCCESS,
      let stats = properties(driver, "Statistics"),
      let read = stats["Bytes (Read)"] as? NSNumber,
      let write = stats["Bytes (Write)"] as? NSNumber
    else { return }
    result.data[key] = (read.uint64Value, write.uint64Value)
  }
  return result
}

private struct Usage {
  let pid: Int32, start: UInt64, rss: UInt64, ticks: UInt64
}
private func processList() -> [Int32: Usage] {
  let count = proc_listallpids(nil, 0)
  guard count > 0 else { return [:] }
  var pids = [Int32](repeating: 0, count: Int(count) + 128)
  let bytes = Int32(pids.count * MemoryLayout<Int32>.stride)
  let n = Int(proc_listallpids(&pids, bytes))
  guard n > 0 else { return [:] }
  var result = [Int32: Usage]()
  var task = proc_taskallinfo()
  let size = Int32(MemoryLayout.size(ofValue: task))
  for pid in pids.prefix(n) where pid > 0 {
    guard proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &task, size) == size else { continue }
    let t = task.ptinfo
    result[pid] = Usage(
      pid: pid, start: task.pbsd.pbi_start_tvsec * 1_000_000 + task.pbsd.pbi_start_tvusec,
      rss: t.pti_resident_size, ticks: t.pti_total_user + t.pti_total_system)
  }
  return result
}
private func processName(_ pid: Int32) -> String {
  var bytes = [CChar](repeating: 0, count: 1024)
  if proc_name(pid, &bytes, UInt32(bytes.count)) > 0 { return String(cString: bytes) }
  return "Process " + String(pid)
}
private func ticks() -> [UInt32]? {
  var info = host_cpu_load_info()
  var count = mach_msg_type_number_t(
    MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
  let host = mach_host_self()
  defer { mach_port_deallocate(mach_task_self_, host) }
  let success = withUnsafeMutablePointer(to: &info) { ptr in
    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
    }
  }
  guard success == KERN_SUCCESS else { return nil }
  return [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
}
// Use the system pressure flag directly. RAM occupancy alone is ambiguous.
enum LivePressure: Int32 {
  case normal = 1, warning = 2, critical = 4

  var label: String {
    switch self {
    case .normal: return "Normal"
    case .warning: return "Warning"
    case .critical: return "Critical"
    }
  }

  static func read() -> LivePressure? {
    var flag: Int32 = 0
    var bytes = MemoryLayout<Int32>.size
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &flag, &bytes, nil, 0) == 0,
      bytes == MemoryLayout<Int32>.size else { return nil }
    return LivePressure(rawValue: flag)
  }
}

private func memory(_ row: inout Fields) {
  row["pressure"] = LivePressure.read()
  var vm = vm_statistics64()
  var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
  let host = mach_host_self()
  defer { mach_port_deallocate(mach_task_self_, host) }
  let success = withUnsafeMutablePointer(to: &vm) { ptr in
    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      host_statistics64(host, HOST_VM_INFO64, $0, &count)
    }
  }
  let total = Double(ProcessInfo.processInfo.physicalMemory) / gib
  row["total"] = total
  if success == KERN_SUCCESS {
    row.merge(Capacity.memory(vm, pageSize: Double(vm_kernel_page_size), totalBytes: total * gib)) {
      $1
    }
  }
  var swap = xsw_usage()
  var length = MemoryLayout.size(ofValue: swap)
  if sysctlbyname("vm.swapusage", &swap, &length, nil, 0) == 0 {
    row["swap"] = Double(swap.xsu_used) / mib
    row["swap_total"] = Double(swap.xsu_total) / mib
  }
}
// macOS publishes both time keys even when only one applies. Resolve the
// direction first. Never infer it from capacity or a nonzero time alone.
struct BatteryReading {
  enum Source: String { case adapter = "Power adapter", battery = "Battery" }
  enum Direction: String { case remaining = "Time remaining", full = "Time to full" }
  let source: Source?
  let charging: Bool?
  let percent: Double?
  let direction: Direction?
  let minutes: Int?
  let calculating: Bool

  init?(_ attributes: Fields) {
    func flag(_ key: String) -> Bool? {
      guard let value = attributes[key] as? NSNumber,
        CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
      return value.boolValue
    }
    func integer(_ key: String) -> Int? {
      guard let value = attributes[key] as? NSNumber,
        CFGetTypeID(value) == CFNumberGetTypeID(),
        let exact = Int32(exactly: value.doubleValue) else { return nil }
      return Int(exact)
    }
    guard attributes[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
      flag(kIOPSIsPresentKey) == true else { return nil }
    if let current = integer(kIOPSCurrentCapacityKey), let maximum = integer(kIOPSMaxCapacityKey),
      maximum > 0, (0...maximum).contains(current) {
      percent = 100 * Double(current) / Double(maximum)
    } else {
      percent = nil
    }
    switch attributes[kIOPSPowerSourceStateKey] as? String {
    case kIOPSBatteryPowerValue: source = .battery
    case kIOPSACPowerValue: source = .adapter
    default: source = nil
    }
    let chargingFlag = flag(kIOPSIsChargingKey)
    // A transition can briefly report an inconsistent pair. Show neither a
    // contradictory charging label nor the old time-to-full estimate.
    charging = source == nil || (source == .battery && chargingFlag == true) ? nil : chargingFlag
    let duration: Int?
    switch (source, charging) {
    case (.battery, false):
      direction = .remaining
      duration = integer(kIOPSTimeToEmptyKey)
    case (.adapter, true):
      direction = .full
      duration = integer(kIOPSTimeToFullChargeKey)
    default:
      direction = nil
      duration = nil
    }
    calculating = duration == -1
    minutes = duration.flatMap { $0 >= 0 ? $0 : nil }
  }
}

private func power(_ row: inout Fields) {
  guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
  else { return }
  for ref in sources {
    guard let fields = IOPSGetPowerSourceDescription(info, ref)?.takeUnretainedValue() as? Fields,
      let reading = BatteryReading(fields) else { continue }
    // Only the numeric percentage belongs to the saved history.
    row["battery"] = reading.percent
    row["power"] = reading
    return
  }
}

final class Sampler {
  private var lastCPU: [UInt32]?
  private var lastTime: Double = 0
  private var net = Counters(), ssd = Counters()
  private var processes = [Int32: Usage]()
  private var processTime: Double?
  private var slowTime = 0.0
  // Owned exclusively by the sampling queue. Never bridge a CPU delta over
  // time spent outside the CPU and memory detail tabs.
  var processSession: UUID? {
    didSet {
      guard oldValue != processSession else { return }
      processes = [:]
      processFields = [:]
      processTime = nil
    }
  }
  private var processFields = Fields(), slow = Fields()
  private var clockFactor: Double = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer) / Double(info.denom) / 1e9
  }()
  func read() -> Fields {
    let now = Date().timeIntervalSince1970
    let elapsed = now - lastTime
    var row: Fields = ["at": Int(now), "cores": ProcessInfo.processInfo.activeProcessorCount]
    let cpu = ticks()
    if let old = lastCPU, let cpu, elapsed > 0, elapsed < 10 {
      let delta = zip(cpu, old).map { Double($0.0 &- $0.1) }
      let total = delta.reduce(0, +)
      if total > 0 {
        row["cpu"] = 100 * (total - delta[2]) / total
        row["user"] = 100 * (delta[0] + delta[3]) / total
        row["system"] = 100 * delta[1] / total
      }
    }
    lastTime = now
    lastCPU = cpu
    memory(&row)
    var load = [Double](repeating: 0, count: 3)
    if getloadavg(&load, 3) == 3 { row["load"] = load[0] }
    let network = networkBytes()
    let disk = diskBytes()
    if let rates = network.rate(from: net, seconds: elapsed) {
      row["download"] = rates.0
      row["upload"] = rates.1
    }
    if let rates = disk.rate(from: ssd, seconds: elapsed) {
      row["read"] = rates.0
      row["write"] = rates.1
    }
    net = network
    ssd = disk
    services("IOAccelerator") { service in
      if let gpu = properties(service, "PerformanceStatistics")?["Device Utilization %"]
        as? NSNumber
      {
        row["gpu"] = gpu.doubleValue
      }
    }
    if now - slowTime >= 9 || now < slowTime {
      slowTime = now
      slow = Capacity.storage()
      power(&slow)
    }
    var boot = timeval()
    var length = MemoryLayout<timeval>.size
    if sysctlbyname("kern.boottime", &boot, &length, nil, 0) == 0 {
      row["uptime"] = Int(now) - Int(boot.tv_sec)
    }
    row["thermal"] = ProcessInfo.processInfo.thermalState.rawValue < 2
    row.merge(rankings(at: now)) { $1 }
    row.merge(slow) { $1 }
    return row
  }

  private func rankings(at now: Double, scan: () -> [Int32: Usage] = processList,
                        name: (Int32) -> String = processName) -> Fields {
    guard processSession != nil else { return [:] }
    // Warm up the first CPU delta on the next live tick, then resume the
    // previous six-second cadence while the user is inspecting processes.
    let interval = processFields["top_cpu"] == nil ? 1.5 : 5.5
    let seconds = processTime.map { now - $0 } ?? 0
    if processTime == nil || seconds >= interval || seconds < 0 {
      let next = scan()
      processFields = [:]
      if seconds > 0, seconds < 15 {
        var busy = [(Int32, Double)]()
        for (pid, item) in next {
          guard let old = processes[pid], old.start == item.start, item.ticks >= old.ticks else {
            continue
          }
          busy.append((pid, Double(item.ticks - old.ticks) * clockFactor / seconds * 100))
        }
        let top = busy.sorted { $0.1 > $1.1 }.prefix(3).map {
          ["name": name($0.0), "value": $0.1] as Fields
        }
        processFields["top_cpu"] = top
      }
      let top = next.values.sorted { $0.rss > $1.rss }.prefix(3).map {
        ["name": name($0.pid), "value": Double($0.rss) / mib] as Fields
      }
      processFields["top_ram"] = top
      processes = next
      processTime = now
    }
    return processFields
  }

  #if OPS_TEST
    static func testProcessDemand() {
      let sampler = Sampler()
      var scans = 0
      func sample(_ now: Double) -> Fields {
        sampler.rankings(at: now, scan: {
          scans += 1
          return [7: Usage(pid: 7, start: 1, rss: 2_097_152, ticks: UInt64(scans) * 100)]
        }, name: { _ in "Synthetic" })
      }
      for tick in 0..<1800 { precondition(sample(Double(tick * 2)).isEmpty) }
      precondition(scans == 0)
      sampler.processSession = UUID()
      let first = sample(3600)
      precondition(first["top_ram"] != nil && first["top_cpu"] == nil && scans == 1)
      precondition((sample(3602)["top_cpu"] as? [Fields])?.count == 1 && scans == 2)
      for t in [3604.0, 3606.0] { precondition(sample(t)["top_cpu"] != nil && scans == 2) }
      precondition(sample(3608)["top_cpu"] != nil && scans == 3)
      sampler.processSession = nil
      precondition(sampler.processes.isEmpty && sampler.processFields.isEmpty)
      precondition(sample(3609).isEmpty && scans == 3)
      sampler.processSession = UUID()
      precondition(sample(3610)["top_cpu"] == nil && scans == 4)
      precondition(sample(3612)["top_cpu"] != nil && scans == 5)
      print("Synthetic process scans: zero over 1,800 idle ticks, fresh baseline after reopening.")
    }
  #endif
}
