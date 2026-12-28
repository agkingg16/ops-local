import Darwin
import Foundation

/// Derive RAM and storage from a single set of counters so the percentages
/// in the menu and the corresponding GiB values always share a denominator.
enum Capacity {
  static let gib = 1_073_741_824.0

  static func memory(_ vm: vm_statistics64, pageSize: Double, totalBytes: Double) -> Fields {
    guard pageSize > 0, totalBytes > 0 else { return [:] }
    let scale = pageSize / gib
    let active = Double(vm.active_count)
    let wired = Double(vm.wire_count)
    let compressed = Double(vm.compressor_page_count)
    let resident = active + Double(vm.inactive_count) + Double(vm.speculative_count)
    let cached = Double(vm.purgeable_count) + Double(vm.external_page_count)
    let used = (resident - cached + wired + compressed) * scale
    var fields: Fields = [
      "wired": wired * scale, "compressed": compressed * scale,
      "ram_legacy": (active + wired + compressed) * scale,
      "ram_cache": cached * scale,
    ]
    guard used >= 0, used <= totalBytes / gib else { return fields }
    fields["ram"] = used
    fields["ram_pct"] = 100 * used / (totalBytes / gib)
    return fields
  }

  static func storage(total: Int64, raw: Int64, important: Int64?) -> Fields {
    guard total > 0, (0...total).contains(raw) else { return [:] }
    // Zero can mean the OS denied this query. Do not report 100% full.
    let estimate = important.flatMap { $0 > 0 && $0 >= raw && $0 <= total ? $0 : nil }
    let available = estimate ?? raw
    var fields: Fields = [
      "disk": Double(total) / gib, "disk_raw_free": Double(raw) / gib,
      "free": Double(available) / gib,
      "disk_used": 100 * Double(total - available) / Double(total),
    ]
    if let estimate {
      fields["disk_reclaimable"] = Double(estimate - raw) / gib
    }
    return fields
  }

  static func storage() -> Fields {
    let url = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
    guard let values = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
      let total = values[.systemSize] as? NSNumber,
      let raw = values[.systemFreeSize] as? NSNumber
    else { return [:] }
    let info = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return storage(
      total: total.int64Value, raw: raw.int64Value,
      important: info?.volumeAvailableCapacityForImportantUsage)
  }

  #if OPS_TEST
    static func check() {
      var vm = vm_statistics64()
      vm.active_count = 300
      vm.inactive_count = 240
      vm.speculative_count = 10
      vm.wire_count = 50
      vm.compressor_page_count = 30
      vm.external_page_count = 145
      vm.purgeable_count = 5
      let sample = memory(vm, pageSize: gib / 10, totalBytes: 64 * gib)
      precondition(sample["ram"] as? Double == 48)
      precondition(sample["ram_pct"] as? Double == 75)
      precondition(sample["ram_legacy"] as? Double == 38)
      vm.external_page_count = 1000
      precondition(memory(vm, pageSize: 4096, totalBytes: 64 * gib)["ram"] == nil)
      let disk = storage(total: 1000, raw: 240, important: 270)
      precondition(disk["disk_used"] as? Double == 73)
      for estimate: Int64? in [nil, 0, -1, 150, 1001] {
        let fallback = storage(total: 1000, raw: 240, important: estimate)
        precondition(fallback["disk_used"] as? Double == 76 && fallback["disk_reclaimable"] == nil)
      }
      precondition(storage(total: 0, raw: 0, important: nil).isEmpty)
    }
  #endif
}
