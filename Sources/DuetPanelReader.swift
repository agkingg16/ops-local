import AppKit
import ApplicationServices

// The only accepted source is the already-open, English Usage panel.
// No app activation, focus changes, prompts, navigation or console output.
enum PanelReadError: String, Error {
  case permission = "Allow this app in macOS Accessibility settings first."
  case closed = "Open Claude Duet to read its limits."
  case panel = "Open Settings → Usage in Claude Duet."
  case incomplete = "Couldn’t confirm a complete Usage panel."
  case ambiguous = "Weekly usage is missing or ambiguous."
  case unchanged = "Reading unchanged for 15 minutes. Refresh the Usage panel."
}

enum DuetPanelReader {
  static func weekly(_ values: [String]) throws -> Double {
    // Bare percentages only count when the entire label is the known
    // All models field. Never reinterpret a daily or remaining percentage.
    let pattern = #"(?i)^(?:All models[,: ]+(?:Details: )?([0-9]{1,3})%(?: of your weekly limit)?|(?:You['’]ve |You have )?used ([0-9]{1,3})% of your weekly limit)[.]?$"#
    let expression = try NSRegularExpression(pattern: pattern)
    var result = Set<Int>()
    for raw in values {
      guard raw.utf8.count < 4096 else { throw PanelReadError.incomplete }
      let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let match = expression.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else {
        let lower = value.lowercased()
        if value.contains("%") && (lower.hasPrefix("all models") || lower.contains("weekly limit")) {
          throw PanelReadError.ambiguous
        }
        continue
      }
      let slot = match.range(at: 1).location == NSNotFound ? 2 : 1
      guard let range = Range(match.range(at: slot), in: value),
            let n = Int(value[range]), n <= 100 else { throw PanelReadError.ambiguous }
      result.insert(n)
    }
    guard result.count == 1, let unique = result.first else { throw PanelReadError.ambiguous }
    return Double(unique)
  }

  static func read(permit: QuotaReadPermit? = nil) throws -> Double {
    try permit?.check()
    guard AXIsProcessTrusted() else { throw PanelReadError.permission }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.anthropic.aibo.macOS")
    guard apps.count <= 1 else { throw PanelReadError.ambiguous }
    guard let pid = apps.first?.processIdentifier, pid > 0 else { throw PanelReadError.closed }
    let app = AXUIElementCreateApplication(pid)
    let deadline = ContinuousClock.now + .seconds(4)
    func get(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
      try permit?.check()
      guard ContinuousClock.now < deadline, AXUIElementSetMessagingTimeout(node, 0.35) == .success else {
        throw PanelReadError.incomplete
      }
      var value: CFTypeRef?
      try permit?.check()
      let status = AXUIElementCopyAttributeValue(node, key as CFString, &value)
      guard ContinuousClock.now < deadline else { throw PanelReadError.incomplete }
      switch status {
      case .success: return value
      case .attributeUnsupported, .noValue: return nil
      default: throw PanelReadError.incomplete
      }
    }
    func usage(_ window: AXUIElement) throws -> Bool {
      guard try get(window, "AXIdentifier") as? String == "com_apple_SwiftUI_Settings_window" else { return false }
      return try get(window, "AXTitle") as? String == "Usage"
    }
    let windows = try get(app, "AXWindows") as? [AXUIElement] ?? []
    let panels = try windows.filter(usage)
    guard panels.count <= 1 else { throw PanelReadError.ambiguous }
    guard let window = panels.first else { throw PanelReadError.panel }
    var remaining = 480, values = [String]()
    func visit(_ node: AXUIElement, depth: Int) throws {
      guard remaining > 0, depth <= 22, try usage(window) else { throw PanelReadError.incomplete }
      remaining -= 1
      var fields = [String]()
      for key in ["AXDescription", "AXValue", "AXTitle", "AXHelp"] {
        if let field = try get(node, key) as? String, !field.isEmpty {
          guard field.utf8.count < 1024 else { throw PanelReadError.incomplete }
          if !fields.contains(field) { fields.append(field) }
        }
      }
      let line = fields.joined(separator: ", ")
      if line.contains("%") { values.append(line) }
      if let raw = try get(node, "AXChildren") {
        guard let children = raw as? [AXUIElement] else { throw PanelReadError.incomplete }
        for child in children { try visit(child, depth: depth + 1) }
      }
    }
    try visit(window, depth: 0)
    guard try usage(window) else { throw PanelReadError.panel }
    try permit?.check()
    return try weekly(values)
  }
}

struct PanelFreshness {
  private var last: (value: Double, changed: Date)?
  mutating func accept(_ percent: Double, now: Date) throws -> CodexUsage {
    guard percent.isFinite, (0...100).contains(percent) else { throw PanelReadError.ambiguous }
    if last?.value != percent { last = (percent, now) }
    guard let last, (0..<900).contains(now.timeIntervalSince(last.changed)) else { throw PanelReadError.unchanged }
    return CodexUsage(windows: [CodexWindow(label: "Weekly limit", usedPercent: percent,
      resetsAt: nil, windowMinutes: 10080)], observedAt: last.changed, resetCredits: nil)
  }
}
