import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Project only numeric summaries from the chart. Never include a profile,
// process name, prompt, provider account or path in the output.
struct HardwareReport {
  struct Row: Identifiable {
    let id: String
    let name: String
    let unit: String
    let count: Int
    let values: [String]

    init(_ widget: Widget, chart: History.Chart, sent: Bool = false) {
      id = sent ? "upload" : widget.route
      switch widget {
      case .cpu: (name, unit) = ("CPU usage", "%")
      case .ram: (name, unit) = ("Memory in use", "GiB")
      case .ssd: (name, unit) = ("SSD available", "GiB")
      case .gpu: (name, unit) = ("GPU activity", "%")
      case .network: (name, unit) = (sent ? "Network sent" : "Network received", "MiB/s")
      case .battery: (name, unit) = ("Battery level", "%")
      case .temperature: (name, unit) = ("CPU temperature", "°C")
      case .fans: (name, unit) = ("Fan 1", "rpm")
      }
      if let series = chart.series[id], series.count > 0,
         series.minimum.isFinite, series.mean.isFinite, series.maximum.isFinite {
        count = series.count
        values = [series.minimum, series.mean, series.maximum].map {
          String(format: "%.6g", locale: Locale(identifier: "en_US_POSIX"), $0)
        }
      } else {
        count = 0
        values = ["", "", ""]
      }
    }
  }

  let rows: [Row]
  let samples: Int
  let first: Date
  let last: Date
  init?(_ chart: History.Chart) {
    guard chart.sampleCount > 0, let start = chart.windowStart, let end = chart.windowEnd,
          start <= end else { return nil }
    first = Date(timeIntervalSince1970: Double(start))
    last = Date(timeIntervalSince1970: Double(end))
    samples = chart.sampleCount
    rows = Widget.allCases.map { Row($0, chart: chart) } + [Row(.network, chart: chart, sent: true)]
  }

  func csv(_ selected: Set<String>) -> String {
    let iso = ISO8601DateFormatter()
    let period = [iso.string(from: first), iso.string(from: last), String(samples)]
    var lines = ["period_start_utc,period_end_utc,saved_samples,metric,unit,readings,low,mean,peak"]
    for row in rows where selected.contains(row.id) {
      let cells = period + [row.name, row.unit, String(row.count)] + row.values
      lines.append(cells.joined(separator: ","))
    }
    return lines.joined(separator: "\r\n") + "\r\n"
  }
}

@MainActor
enum ReportWindow {
  private static var window: NSWindow?
  static func clear() {
    window?.close()
    window = nil
  }

  static func show(_ chart: History.Chart, selection: Set<Widget>) {
    guard let report = HardwareReport(chart) else { NSSound.beep(); return }
    let panel = window ?? NSWindow(contentRect: NSRect(x: 0, y: 0, width: 735, height: 540),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
    panel.isRestorable = false
    panel.isReleasedWhenClosed = false
    panel.title = "Hardware report · " + HistoryTransfer.profileLabel
    panel.contentMinSize = NSSize(width: 690, height: 440)
    var keys = Set(selection.map(\.route))
    if selection.contains(.network) { keys.insert("upload") }
    let host = NSHostingView(rootView: HardwareReportView(report: report, selected: keys))
    // A scroll view has no useful intrinsic height for a resizable AppKit window.
    host.sizingOptions = []
    let size = panel.contentLayoutRect.size
    panel.contentView = host
    panel.setContentSize(size)
    if window == nil { panel.center() }
    window = panel
    panel.makeKeyAndOrderFront(nil)
  }
}

private struct HardwareReportView: View {
  let report: HardwareReport
  @State var selected: Set<String>
  @State private var notice = ""

  private func save() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.commaSeparatedText]
    panel.message = "Export hardware report from " + HistoryTransfer.profileLabel
    panel.nameFieldStringValue = "Ops-Local-\(Int(report.last.timeIntervalSince1970)).csv"
    panel.canCreateDirectories = true
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try Data(report.csv(selected).utf8).write(to: url, options: .atomic)
      notice = selected.count == 1 ? "Saved one metric." : "Saved \(selected.count) metrics."
    } catch { notice = "Couldn’t save the report. Choose a writable folder." }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Hardware report").font(.title.bold())
      Text("\(report.first.formatted(date: .abbreviated, time: .standard)) – \(report.last.formatted(date: .abbreviated, time: .standard))")
        .monospacedDigit()
      Text(report.samples == 1
        ? "One saved sample. Choose which metrics to include in the CSV."
        : "\(report.samples) saved samples. Choose which metrics to include in the CSV.")
        .foregroundStyle(.secondary)
      ScrollView {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 9) {
          GridRow {
            Text("Metric").gridColumnAlignment(.leading)
            Text("Unit").gridColumnAlignment(.leading)
            Text("Readings")
            Text("Low")
            Text("Mean")
            Text("Peak")
          }.font(.headline)
          ForEach(report.rows) { row in
            Divider()
            GridRow {
              Toggle(row.name, isOn: Binding(get: { selected.contains(row.id) }, set: { include in
                if include { selected.insert(row.id) } else { selected.remove(row.id) }
                notice = ""
              }))
              Text(row.unit)
              Text("\(row.count)")
              ForEach(0..<3, id: \.self) { index in
                Text(verbatim: row.count == 0 ? "—" : row.values[index]).frame(minWidth: 76, alignment: .trailing)
              }
            }.monospacedDigit()
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      Text("Readings count measurements for each metric. A dash exports as a blank field. Dates are shown in local time and saved in UTC.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Select all") { selected = Set(report.rows.map(\.id)); notice = "" }
        Button("Clear selection") { selected.removeAll(); notice = "" }
        Spacer()
        Text(notice).font(.callout)
        Button("Save CSV…", action: save).disabled(selected.isEmpty).buttonStyle(.borderedProminent)
          .keyboardShortcut("s")
      }
    }.padding(20)
  }
}

#if OPS_TEST
extension HardwareReport {
  static func check() {
    var chart = History.Chart(hours: 24)
    chart.windowEnd = 1_800_000_000
    precondition(HardwareReport(chart) == nil)
    let row: Fields = ["cpu": 0, "upload": 1.25, "download": 0, "private": "sensitive", "name": "private", "ram": 6, "fan1_rpm": 2200]
    chart.append(row, at: 1_799_999_800)
    chart.append(["cpu": 10.5, "fan1_rpm": 1200, "unknown": 999], at: 1_799_999_900)
    let report = HardwareReport(chart)!
    let outgoing = report.csv(["upload"])
    precondition(outgoing.contains("Network sent,MiB/s,1,1.25,1.25,1.25"))
    precondition(!outgoing.contains("Network received"))
    let csv = report.csv(["cpu", "gpu", "ram", "fan1_rpm"])
    let rows = csv.components(separatedBy: "\r\n").filter { !$0.isEmpty }
    precondition(rows.count == 5 && rows.allSatisfy { $0.components(separatedBy: ",").count == 9 })
    precondition(rows[1].hasSuffix(",2,CPU usage,%,2,0,5.25,10.5"))
    precondition(rows[2].hasSuffix(",Memory in use,GiB,1,6,6,6"))
    precondition(rows[3].hasSuffix(",GPU activity,%,0,,,"))
    precondition(rows[4].hasSuffix(",Fan 1,rpm,2,1200,1700,2200"))
    precondition(!csv.contains("sensitive") && !csv.contains("private") && !csv.contains("999"))
    precondition(!csv.contains("SSD") && !csv.contains("Battery"))
    precondition(report.last.timeIntervalSince(report.first) == 86400)
    print("Hardware report verified selection, missing values, UTC interval, raw mean and field allowlist.")
  }
}
#endif
