import AppKit

private extension BatteryReading {
  var estimate: (String, String) {
    guard let direction else {
      return ("Battery estimate", source == .adapter && charging == false ? "Not charging" : "—")
    }
    guard let minutes else { return (direction.rawValue, calculating ? "Calculating" : "—") }
    let wholeHours = minutes / 60
    let remainder = minutes % 60
    let text: String
    if wholeHours >= 1_000 { text = "999h+" }
    else if wholeHours == 0 { text = "\(minutes)m" }
    else if remainder == 0 { text = "\(wholeHours)h" }
    else { text = "\(wholeHours)h \(remainder)m" }
    return (direction.rawValue, text)
  }

  var summary: String {
    var parts = [String]()
    if let source { parts.append(source == .battery ? "On battery" : source.rawValue) }
    if charging == true { parts.append("Charging") }
    if direction != nil || (source == .adapter && charging == false) {
      let (title, value) = estimate
      if direction == nil { parts.append(value) }
      else { parts.append(title + " " + (value == "—" ? "unavailable" : value)) }
    }
    return parts.joined(separator: " · ")
  }
}

enum Widget: Int, CaseIterable {
  case cpu, ram, ssd, gpu, network, battery, temperature, fans
  private var spec: (label: String, title: String, symbol: String, field: String, color: NSColor) {
    switch self {
    case .cpu: return ("CPU", "CPU usage", "cpu", "cpu", .systemIndigo)
    case .ram: return ("RAM", "Memory in use", "memorychip", "ram", .systemBlue)
    case .ssd: return ("SSD", "SSD storage", "internaldrive", "free", .systemTeal)
    case .gpu: return ("GPU", "GPU activity", "square.stack.3d.up", "gpu", .systemPink)
    case .network: return ("Net", "Network", "network", "download", .systemGreen)
    case .battery: return ("Batt", "Battery", "battery.75percent", "battery", .systemGreen)
    case .temperature:
      return ("Temp", "Temperature", "thermometer.medium", "cpu_temp_c", .systemOrange)
    case .fans: return ("Fans", "Fan speed", "fanblades", "fan1_rpm", .systemPurple)
    }
  }
  var label: String { spec.label }
  var title: String { spec.title }
  var symbol: String { spec.symbol }
  var chartIndex: Int { rawValue + 1 }
  var route: String { spec.field }
  var color: NSColor { spec.color }
  var miniLabel: String {
    switch self {
    case .network: return "↓ Net"
    case .fans: return "RPM"
    case .temperature: return "CPU °C"
    default: return label
    }
  }
  var key: String {
    switch self {
    case .ram: return "ram_pct"
    case .ssd: return "disk_used"
    default: return route
    }
  }
  var displayOption: (key: String, standard: String, alternate: String)? {
    switch self {
    case .battery: return ("batteryTime", "Charge level", "Time estimate when available")
    case .ram: return ("ramCapacity", "Percent in use", "GiB in use")
    case .ssd: return ("ssdCapacity", "Percent used", "Available space")
    case .temperature: return ("fahrenheit", "Celsius", "Fahrenheit")
    case .network: return ("sent", "Receive rate", "Send rate")
    default: return nil
    }
  }

  func menuReading(_ data: Fields, alternate: Bool) -> MenuReading {
    if self == .battery {
      let power = data["power"] as? BatteryReading
      let level = mini(data)
      let description = [spoken(level), power?.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
      if alternate, let power, let direction = power.direction, power.minutes != nil {
        let value = power.estimate.1
        return MenuReading(label: direction == .full ? "To full" : "Time left",
          value: value, spoken: description)
      }
      // Fall back to the percentage when idle, calculating or unavailable.
      return MenuReading(label: miniLabel, value: level, spoken: description)
    }
    if alternate && self == .temperature {
      guard let celsius = number(data, route) else {
        return MenuReading(label: "CPU °F", value: "—", spoken: "CPU temperature unavailable")
      }
      let degrees = String(format: "%.0f", celsius * 1.8 + 32)
      return MenuReading(label: "CPU °F", value: degrees + "°",
        spoken: "CPU " + degrees + " degrees Fahrenheit")
    }
    if alternate && self == .network {
      let value = mini(data, overrideKey: "upload")
      return MenuReading(label: "↑ Net", value: value,
        spoken: value == "—" ? "Network sent unavailable" : "Network sent " + value)
    }
    if alternate && (self == .ram || self == .ssd) {
      let rawFree = self == .ssd && data["disk_reclaimable"] == nil
      let label = self == .ram ? "RAM used" : rawFree ? "SSD free" : "SSD avail."
      let title = self == .ram ? "Memory in use" : rawFree ? "SSD free space" : "SSD available"
      guard let amount = number(data, route), amount >= 0 else {
        return MenuReading(label: label, value: "—", spoken: title + " unavailable")
      }
      let value = self == .ssd && amount >= 1024
        ? String(format: "%.1f TiB", amount / 1024)
        : String(format: amount >= 100 ? "%.0f GiB" : "%.1f GiB", amount)
      return MenuReading(label: label, value: value, spoken: title + " · " + value)
    }
    let value = mini(data)
    return MenuReading(label: miniLabel, value: value, spoken: spoken(value))
  }

  func mini(_ data: Fields, overrideKey: String? = nil) -> String {
    guard let value = number(data, overrideKey ?? key) else { return "—" }
    switch self {
    case .network:
      if value == 0 { return "0 B/s" }
      if value < 1 / 1024 { return String(format: "%.0f B/s", value * 1_048_576) }
      if value < 1 { return String(format: "%.0f KiB/s", value * 1024) }
      if value >= 1024 { return String(format: "%.1f GiB/s", value / 1024) }
      return String(format: value < 10 ? "%.1f MiB/s" : "%.0f MiB/s", value)
    case .temperature: return String(format: "%.0f°", value)
    case .fans: return String(format: "%.0f", value)
    default: return String(format: "%.0f%%", value)
    }
  }
  func spoken(_ value: String) -> String {
    if value == "—" { return title + " unavailable" }
    switch self {
    case .network: return "Network received " + value
    case .temperature: return "CPU " + value + " Celsius"
    case .fans: return "Fan 1 · " + value + " rpm"
    case .ssd: return "SSD used " + value
    default: return title + " · " + value
    }
  }
  func format(_ data: Fields) -> (String, String, [(String, String)]) {
    func value(_ key: String, _ format: String) -> String {
      number(data, key).map { String(format: format, $0) } ?? "—"
    }
    func rate(_ key: String) -> String {
      guard let v = number(data, key) else { return "—" }
      if v < 1 / 1024 { return String(format: "%.0f B/s", v * 1_048_576) }
      if v >= 1024 { return String(format: "%.2f GiB/s", v / 1024) }
      return v < 1 ? String(format: "%.1f KiB/s", v * 1024) : String(format: "%.2f MiB/s", v)
    }
    func top(_ field: String, _ format: String) -> [(String, String)] {
      let items = (data[field] as? [Fields] ?? []).prefix(3)
      return items.compactMap { entry in
        guard let name = entry["name"] as? String, let n = number(entry, "value") else {
          return nil
        }
        return (name, String(format: format, n))
      }
    }
    let degrees = "%.1f °C"
    let percent = "%.1f%%"
    let capacity = "%.1f GiB"
    let rpm = "%.0f rpm"
    switch self {
    case .cpu:
      return (
        value("cpu", percent), "Across all logical cores",
        [
          ("User", value("user", percent)), ("System", value("system", percent)),
          ("Load · 1 minute", value("load", "%.2f")),
          ("CPU temperature", value("cpu_temp_c", degrees)),
        ] + top("top_cpu", percent)
      )
    case .ram:
      return (
        value("ram", capacity), "Memory pressure · " + ((data["pressure"] as? LivePressure)?.label ?? "Unavailable"),
        [
          ("Physical memory", value("total", capacity)), ("Wired", value("wired", capacity)),
          ("Compressed", value("compressed", capacity)), ("Swap in use", value("swap", "%.0f MiB")),
        ] + top("top_ram", "%.0f MiB")
      )
    case .ssd:
      return (
        value("free", capacity),
        data["disk_reclaimable"] == nil
          ? "Free · estimate unavailable" : "Available incl. reclaimable",
        [
          ("Used", value("disk_used", percent)),
          ("Raw free space", value("disk_raw_free", capacity)),
          ("Read", rate("read")), ("Write", rate("write")),
          ("SSD temperature", value("ssd_temp_c", degrees)),
          ("SSD life remaining", value("ssd_life_remaining_pct", percent)),
          ("Media errors", value("ssd_media_errors", "%.0f")),
        ]
      )
    case .gpu:
      return (
        value("gpu", percent), "Device utilization",
        [
          ("GPU temperature", value("gpu_temp_c", degrees)), ("CPU usage", value("cpu", percent)),
          ("Memory in use", value("ram", capacity)), ("Fan 1", value("fan1_rpm", rpm)),
          ("Fan 2", value("fan2_rpm", rpm)),
        ]
      )
    case .network:
      return (
        rate("download"), "Incoming traffic",
        [
          ("↓ Received", rate("download")), ("↑ Sent", rate("upload")),
          ("Interfaces", "Ethernet + Wi-Fi"), ("Tunnels and loopback", "Excluded"),
        ]
      )
    case .battery:
      let power = data["power"] as? BatteryReading
      let state = power?.source?.rawValue ?? "—"
      let charge = power?.charging.map { $0 ? "Yes" : "No" } ?? "—"
      let uptime =
        number(data, "uptime").map { String(format: "%dh %dm", Int($0) / 3600, Int($0 / 60) % 60) }
        ?? "—"
      return (
        value("battery", "%.0f%%"), "Charge level",
        [
          ("Power source", state), ("Charging", charge),
          power?.estimate ?? ("Battery estimate", "—"),
          ("Battery temperature", value("battery_temp_c", degrees)), ("Uptime", uptime),
          ("Estimated capacity", value("battery_health_pct", percent)),
          ("Cycle count", value("battery_cycle_count", "%.0f")),
        ]
      )
    case .temperature:
      return (
        value("cpu_temp_c", degrees), "CPU sensor average",
        [
          ("CPU", value("cpu_temp_c", degrees)), ("GPU", value("gpu_temp_c", degrees)),
          ("Battery", value("battery_temp_c", degrees)), ("SSD", value("ssd_temp_c", degrees)),
          ("Fan 1", value("fan1_rpm", rpm)), ("Fan 2", value("fan2_rpm", rpm)),
        ]
      )
    case .fans:
      return (
        value("fan1_rpm", rpm), "Fan 1 speed",
        [
          ("Fan count", value("fan_count", "%.0f")), ("Fan 1", value("fan1_rpm", rpm)),
          ("Fan 2", value("fan2_rpm", rpm)),
          ("CPU temperature", value("cpu_temp_c", degrees)),
          ("GPU temperature", value("gpu_temp_c", degrees)),
        ]
      )
    }
  }
}

private func drawText(
  _ text: String, _ font: NSFont, _ color: NSColor, _ rect: NSRect,
  _ align: NSTextAlignment = .left
) {
  let paragraph = NSMutableParagraphStyle()
  paragraph.alignment = align
  paragraph.lineBreakMode = .byTruncatingTail
  (text as NSString).draw(
    in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
}
struct MenuReading {
  let label: String
  let value: String
  let spoken: String
}

func miniImage(_ widget: Widget, _ text: String, label: String? = nil) -> NSImage {
  let capacity = (widget == .ram || widget == .ssd) && (label ?? widget.miniLabel) != widget.miniLabel
  let duration = widget == .battery && (label ?? widget.miniLabel) != widget.miniLabel
  let width: CGFloat = widget == .network ? 72 : duration ? 76 : capacity ? 63 : (widget == .temperature ? 39 : 37)
  let image = NSImage(size: NSSize(width: width, height: 22), flipped: true) { rect in
    drawText(
      label ?? widget.miniLabel, .systemFont(ofSize: 9, weight: .semibold), .black,
      NSRect(x: 0, y: -0.5, width: rect.width, height: 11.5), .center)
    drawText(
      text, .monospacedDigitSystemFont(ofSize: 11, weight: .bold), .black,
      NSRect(x: 0, y: 9, width: rect.width, height: 13), .center)
    return true
  }
  image.isTemplate = true
  return image
}

final class DetailView: NSView {
  static let chartHelp = "Option–Left and Option–Right inspect samples. Escape returns to live readings."
  var widget = Widget.cpu {
    didSet { if oldValue != widget { endInspection() } }
  }
  var data = Fields()
  override var isFlipped: Bool { true }
  private(set) var inspected: Int?
  private var history: [[Any]] { data["history"] as? [[Any]] ?? [] }
  private lazy var timeFormat: DateFormatter = {
    let format = DateFormatter()
    format.timeStyle = .medium
    return format
  }()

  private var secondary: (column: Int, primary: String, secondary: String)? {
    let next = Widget.allCases.count + 1
    switch widget {
    case .network: return (next, "Received", "Sent")
    case .temperature: return (next + 1, "CPU", "GPU")
    case .fans: return (next + 2, "Fan 1", "Fan 2")
    default: return nil
    }
  }

  private func value(_ column: Int, in row: [Any]) -> Double? {
    guard row.indices.contains(column), let n = row[column] as? NSNumber, n.doubleValue.isFinite
    else { return nil }
    return n.doubleValue
  }

  private var values: [Double?] { history.map { value(widget.chartIndex, in: $0) } }

  var inspectionText: String? {
    guard let inspected, let row = history.first(where: { $0.first as? Int == inspected })
    else { return nil }
    let caption = timeFormat.string(from: Date(timeIntervalSince1970: Double(inspected)))
    if let secondary {
      return ([caption, reading(secondary.primary, column: widget.chartIndex, in: row),
               reading(secondary.secondary, column: secondary.column, in: row)]).joined(separator: " · ")
    }
    return caption + " · " + reading(widget.label, column: widget.chartIndex, in: row)
  }

  private func reading(_ name: String, column: Int, in row: [Any]) -> String {
    name + " " + (value(column, in: row).map(shortValue) ?? "No sample")
  }

  func inspect(step: Int) {
    let times = history.compactMap { $0.first as? Int }
    guard !times.isEmpty else { return }
    let i = inspected.flatMap { times.firstIndex(of: $0) } ?? (times.count - 1)
    inspected = times[min(times.count - 1, max(0, i + step))]
    setAccessibilityValue(inspectionText)
    NSAccessibility.post(element: self, notification: .valueChanged)
    needsDisplay = true
  }

  func endInspection() {
    guard inspected != nil else { return }
    inspected = nil
    setAccessibilityValue(nil)
    needsDisplay = true
  }

  private func shortValue(_ n: Double) -> String {
    switch widget {
    case .network:
      return n < 1 ? String(format: "%.0f KiB/s", n * 1024) : String(format: "%.1f MiB/s", n)
    case .fans: return String(format: "%.0f rpm", n)
    case .temperature: return String(format: "%.1f °C", n)
    case .ram, .ssd: return String(format: "%.1f GiB", n)
    default: return String(format: "%.1f%%", n)
    }
  }
  func update() {
    if let inspected, !history.contains(where: { $0.first as? Int == inspected }) { endInspection() }
    let (value, note, rows) = widget.format(data)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityHelp(Self.chartHelp)
    toolTip = Self.chartHelp
    let valid = values.compactMap { $0 }
    let chart =
      valid.isEmpty
      ? "No history"
      : "Lowest " + shortValue(valid.min()!) + ", highest " + shortValue(valid.max()!)
    setAccessibilityLabel(
      ([widget.title, value, note, chart] + rows.map { $0.0 + " " + $0.1 }).joined(separator: ", "))
    needsDisplay = true
  }
  private func rule(_ y: CGFloat) {
    NSColor.separatorColor.setFill()
    NSRect(x: 0, y: y, width: bounds.width, height: 0.5).fill()
  }
  override func draw(_ rect: NSRect) {
    let (value, note, rows) = widget.format(data)
    let w = bounds.width
    // The symbol/label pair is stable across refreshes. The changing
    // value stays right aligned and never shifts the navigation.
    let iconBox = NSRect(x: 0, y: 5, width: 36, height: 36)
    widget.color.withAlphaComponent(0.12).setFill()
    NSBezierPath(roundedRect: iconBox, xRadius: 10, yRadius: 10).fill()
    let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
      .applying(.init(hierarchicalColor: widget.color))
    if let icon = NSImage(systemSymbolName: widget.symbol, accessibilityDescription: nil)?
      .withSymbolConfiguration(config)
    {
      let size = icon.size
      let scale = min(1, 24 / max(size.width, size.height))
      icon.draw(
        in: NSRect(
          x: iconBox.midX - size.width * scale / 2, y: iconBox.midY - size.height * scale / 2,
          width: size.width * scale, height: size.height * scale), from: .zero,
        operation: .sourceOver,
        fraction: 1, respectFlipped: true, hints: nil)
    }
    let valueFont = NSFont.monospacedDigitSystemFont(
      ofSize: value.count > 10 ? 21 : 25, weight: .semibold)
    let valueWidth = ceil((value as NSString).size(withAttributes: [.font: valueFont]).width) + 2
    drawText(
      widget.title, .systemFont(ofSize: 15, weight: .semibold), .labelColor,
      NSRect(x: 46, y: 4, width: w - valueWidth - 54, height: 21))
    drawText(
      value, valueFont, .labelColor, NSRect(x: w - valueWidth, y: 7, width: valueWidth, height: 34),
      .right)
    drawText(
      note, .systemFont(ofSize: 11.5), .secondaryLabelColor,
      NSRect(x: 46, y: 25, width: w - valueWidth - 50, height: 18))

    let ranked = widget == .cpu || widget == .ram
    let gap: CGFloat = ranked && rows.count > 4 ? 22 : 0
    let rowHeight: CGFloat = rows.count >= 7 ? 23 : 26
    let tableTop = bounds.height - CGFloat(rows.count) * rowHeight - gap - 3
    let chartBox = NSRect(x: 3, y: 57, width: w - 6, height: tableTop - 89)
    let secondaryValues = secondary.map { series in history.map { self.value(series.column, in: $0) } } ?? []
    let cursor = inspected.flatMap { stamp in history.firstIndex { $0.first as? Int == stamp } }
    drawChart(values, secondary: secondaryValues, cursor: cursor, in: chartBox)
    let seconds = (history.last?.first as? Int ?? 0) - (history.first?.first as? Int ?? 0)
    let span =
      seconds >= 60
      ? "Last \(seconds / 60)m \(seconds % 60)s"
      : (seconds > 0 ? "Last \(seconds)s" : "First reading")
    let chartLabelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    let caption = NSRect(x: 0, y: chartBox.maxY + 5, width: w, height: 16)
    if let inspectionText {
      drawText(inspectionText, chartLabelFont, .labelColor, caption)
    } else {
      drawText(span, chartLabelFont, .secondaryLabelColor, caption)
      let summary: String
      if let series = secondary {
        summary = series.primary + " (solid)   " + series.secondary + " (dashed)"
      } else if let low = values.compactMap({ $0 }).min(), let high = values.compactMap({ $0 }).max() {
        summary = "Low " + shortValue(low) + "    High " + shortValue(high)
      } else {
        summary = ""
      }
      drawText(summary, chartLabelFont, .secondaryLabelColor, caption, .right)
    }
    rule(tableTop - 4)
    for (i, row) in rows.enumerated() {
      let y = tableTop + CGFloat(i) * rowHeight + (i >= 4 ? gap : 0)
      let isProcess = ranked && i >= 4
      if isProcess && i == 4 {
        rule(y - gap + 1)
        drawText(
          widget == .cpu ? "Top processes · 100% per core" : "Top processes · resident memory",
          .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor,
          NSRect(x: 0, y: y - gap + 5, width: w, height: 16))
      }
      let x: CGFloat = isProcess ? 22 : 0
      if isProcess {
        drawText(
          String(i - 3), .monospacedDigitSystemFont(ofSize: 11, weight: .medium),
          .secondaryLabelColor,
          NSRect(x: 0, y: y + 5, width: 16, height: 16))
      }
      drawText(
        row.0, .systemFont(ofSize: 12.5), isProcess ? .labelColor : .secondaryLabelColor,
        NSRect(x: x, y: y + 3, width: w - 128 - x, height: 19))
      drawText(
        row.1, .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium), .labelColor,
        NSRect(x: w - 128, y: y + 3, width: 128, height: 19), .right)
    }
  }
  private func drawChart(_ values: [Double?], secondary: [Double?], cursor: Int?, in box: NSRect) {
    let valid = (values + secondary).compactMap { $0 }
    let floor: Double
    let ceiling: Double
    let maxValue = valid.max() ?? 0
    switch widget {
    case .cpu, .gpu, .battery:
      floor = 0
      ceiling = 100
    case .ram:
      floor = 0
      ceiling = max(1, number(data, "total") ?? maxValue)
    case .ssd, .temperature:
      floor = (valid.min() ?? 0) - 0.3
      ceiling = maxValue + 0.3
    default:
      floor = 0
      ceiling = max(0.01, maxValue * 1.1)
    }
    NSColor.separatorColor.withAlphaComponent(0.22).setFill()
    for y in [box.minY, box.midY, box.maxY] {
      NSRect(x: box.minX, y: y, width: box.width, height: 0.5).fill()
    }
    if valid.isEmpty {
      drawText(
        "No reading", .systemFont(ofSize: 12), .secondaryLabelColor,
        NSRect(x: 0, y: box.midY - 8, width: box.width, height: 18), .center)
      return
    }
    func x(_ index: Int) -> CGFloat {
      box.maxX - box.width * CGFloat(values.count - 1 - index) / CGFloat(max(1, values.count - 1))
    }
    if let cursor {
      NSColor.secondaryLabelColor.setFill()
      NSRect(x: x(cursor), y: box.minY, width: 1, height: box.height).fill()
    }
    func drawSeries(_ samples: [Double?], color: NSColor, dashed: Bool) {
      let path = NSBezierPath()
      let area = NSBezierPath()
      var previous: NSPoint?
      var marks = [NSPoint]()
      for (i, sample) in samples.enumerated() {
        guard let sample else {
          previous = nil
          continue
        }
        let y = box.maxY - box.height * max(0, min(1, (sample - floor) / (ceiling - floor)))
        let point = NSPoint(x: x(i), y: y)
        if previous == nil {
          path.move(to: point)
          area.move(to: NSPoint(x: point.x, y: box.maxY))
        } else {
          path.line(to: point)
        }
        area.line(to: point)
        previous = point
        let start = i == 0 || samples[i - 1] == nil
        let end = i == samples.count - 1 || samples[i + 1] == nil
        if end {
          area.line(to: NSPoint(x: point.x, y: box.maxY))
          area.close()
        }
        if cursor == i || (cursor == nil && end) || (start && end) { marks.append(point) }
      }
      if dashed {
        path.setLineDash([5, 3], count: 2, phase: 0)
      } else {
        NSGradient(
          starting: color.withAlphaComponent(0.16), ending: color.withAlphaComponent(0.01)
        )?.draw(in: area, angle: 90)
      }
      color.setStroke()
      path.lineJoinStyle = .round
      path.lineWidth = 1.8
      path.stroke()
      color.setFill()
      for mark in marks {
        NSBezierPath(ovalIn: NSRect(x: mark.x - 2.5, y: mark.y - 2.5, width: 5, height: 5)).fill()
      }
    }
    drawSeries(values, color: widget.color, dashed: false)
    drawSeries(secondary, color: .secondaryLabelColor, dashed: true)
  }
}
