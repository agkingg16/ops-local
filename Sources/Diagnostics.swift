import AppKit
import SwiftUI

// Keep only timestamps, availability and write status. No process or user data.
@MainActor final class Diagnostics: ObservableObject {
  static let shared = Diagnostics()
  private(set) var sampleAt: Date?
  private(set) var sensorsAt: Date?
  private(set) var available = Set<Widget>()
  private(set) var sentAvailable = false
  @Published private(set) var writeFailed = false
  private(set) var confirmedAt: Date?
  private(set) var failedAt: Date?
  private var window: NSWindow?

  func update(_ row: Fields) {
    sampleAt = number(row, "at").map(Date.init(timeIntervalSince1970:))
    sensorsAt = number(row, "sensors_at").map(Date.init(timeIntervalSince1970:))
    available = Set(Widget.allCases.filter { number(row, $0.route) != nil })
    sentAvailable = number(row, "upload") != nil
    if row["recorded"] as? Bool == true { confirmedAt = sampleAt }
    if let saved = row["recorded"] as? Bool, writeFailed == saved {
      if !saved { failedAt = Date() }
      writeFailed = !saved
    }
  }

  func status(_ meter: Widget, now: Date) -> String {
    guard let sampleAt else { return "Waiting for first sample" }
    guard (0..<10).contains(now.timeIntervalSince(sampleAt)) else { return "Delayed" }
    if meter == .fans || meter == .temperature {
      guard let sensorsAt, (0..<15).contains(now.timeIntervalSince(sensorsAt))
        else { return "No recent sensor read" }
    }
    if meter == .network {
      if available.contains(meter) && sentAvailable { return "Both rates measured" }
      if available.contains(meter) { return "Send rate unavailable" }
      if sentAvailable { return "Receive rate unavailable" }
    }
    return available.contains(meter) ? "Measured" : "Unavailable"
  }

  func show() {
    if window == nil {
      let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 530, height: 570),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
      panel.title = profileName.map { "Diagnostics · \($0)" } ?? "Diagnostics · Ops Local"
      panel.isRestorable = false
      panel.isReleasedWhenClosed = false
      let host = NSHostingView(rootView: DiagnosticView(state: self))
      host.sizingOptions = []
      panel.contentView = host
      panel.contentMinSize = NSSize(width: 480, height: 400)
      panel.setContentSize(NSSize(width: 530, height: 570))
      panel.center()
      window = panel
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

// Only render the collectors’ in-memory summaries. No scanning or permission prompts.
@MainActor private struct CollectorOverview: View {
  let activity: String
  let workflow: String
  let sessions: String
  let gemini: String

  private func row(_ title: String, _ status: String, open: @escaping () -> Void) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        Text(status).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }.accessibilityElement(children: .combine)
      Spacer(minLength: 0)
      Button("Manage…", action: open).accessibilityLabel("Manage \(title)")
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Activity collection").font(.headline).accessibilityAddTraits(.isHeader)
      row("App activity", activity) { AppActivity.show() }
      row("Workflow results", workflow) { WorkflowResults.show() }
      row("Session activity", sessions) { UsageMetadata.show() }
      row("Gemini CLI sessions", gemini) { GeminiSessions.show() }
    }
  }
}

private struct DiagnosticView: View {
  @ObservedObject var state: Diagnostics
  @ObservedObject var checks = BackgroundCollection.shared
  @ObservedObject var connections = Connections.shared
  @State private var installed = Set<String>()
  private func inspectTools() {
    installed = Set(LocalTool.allCases.filter { connections.executable($0) != nil }.map(\.rawValue))
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 2)) { _ in
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text("Live readings").font(.title2.bold())
          if let date = state.sampleAt {
            Text("Last sample \(date.formatted(date: .abbreviated, time: .standard))")
              .foregroundStyle(.secondary)
          }
          ForEach(Widget.allCases, id: \.rawValue) { widget in
            let status = state.status(widget, now: .now)
            HStack {
              Label(widget.title, systemImage: widget.symbol)
              Spacer()
              Text(status).foregroundStyle(status.hasPrefix("Measured") || status.hasSuffix("measured") ? Color.secondary : .orange)
            }
          }
          Text("Some Macs lack a battery, fans or supported temperature sensors. Rates need two samples after wake.")
            .font(.callout).foregroundStyle(.secondary)
          Divider()
          Text("Hardware history").font(.headline)
          if state.writeFailed {
            Label("Couldn’t save history. Check free space and profile permissions. Ops Local will retry.",
              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
          } else if state.confirmedAt == nil {
            Text("Waiting for the first confirmed recording")
          } else if !(0..<10).contains(Date().timeIntervalSince(state.confirmedAt ?? .distantPast)) {
            Text("Recording status delayed · check live samples").foregroundStyle(.orange)
          } else if let date = state.failedAt {
            Text("Recording recovered after a failure at \(date.formatted(date: .abbreviated, time: .standard)).")
          } else {
            Text("Recorder responding · no errors reported this session")
          }
          Divider()
          CollectorOverview(activity: AppActivity.healthSummary(),
                            workflow: WorkflowResults.healthSummary(),
                            sessions: UsageMetadata.healthSummary(), gemini: GeminiSessions.healthSummary())
          Divider()
          HStack {
            Text("Automatic limits").font(.headline)
            Spacer()
            Button("Manage…") { checks.show() }
          }
          if !checks.warning.isEmpty { Text(checks.warning).foregroundStyle(.orange) }
          ForEach(BackgroundCollection.sources) { source in
            HStack {
              Text(source == .gemini ? "Antigravity" : source.title)
              Spacer()
              Text(checks.status(source, now: Date())).multilineTextAlignment(.trailing).foregroundStyle(.secondary)
            }
          }
          Divider()
          HStack {
            Text("Optional AI tools").font(.headline)
            Spacer()
            Button("Check files", action: inspectTools)
          }
          .onAppear(perform: inspectTools)
          .onChange(of: connections.paths) { inspectTools() }
          ForEach(LocalTool.allCases, id: \.rawValue) { tool in
            HStack {
              Text(tool.name)
              Spacer()
              Text(connections.unreadable ? "Settings unreadable" :
                installed.contains(tool.rawValue) ? "Installed" : "Not found").foregroundStyle(.secondary)
            }
          }
          Text("This checks files on this Mac only. Sign-in and account limits are checked separately.")
            .font(.callout).foregroundStyle(.secondary)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}

#if OPS_TEST
extension Diagnostics {
  static func check() {
    // At the minimum panel width, a long error must expand the row without clipping.
    func height(_ status: String) -> CGFloat {
      let overview = CollectorOverview(activity: "Off", workflow: "Enabled", sessions: status, gemini: "Off")
      return NSHostingView(rootView: overview.frame(width: 440)).fittingSize.height
    }
    let normal = height("Off")
    precondition(normal > 0 && height(String(repeating: "Incomplete check. ", count: 10)) > normal)
    let test = Diagnostics()
    let now = Date(timeIntervalSince1970: 100)
    test.update(["at": 99, "sensors_at": 101, "cpu_temp_c": 50])
    precondition(test.confirmedAt == nil && test.status(.temperature, now: now) == "No recent sensor read")
    test.update(["at": 99, "cpu": 0, "sensors_at": 80, "cpu_temp_c": 50, "recorded": false])
    precondition(test.writeFailed && test.status(.cpu, now: now) == "Measured")
    precondition(test.status(.temperature, now: now) == "No recent sensor read")
    precondition(test.status(.gpu, now: now) == "Unavailable")
    precondition(test.status(.cpu, now: now.addingTimeInterval(10)) == "Delayed")
    test.update(["at": 100, "recorded": true, "upload": 0])
    precondition(!test.writeFailed && test.failedAt != nil && test.confirmedAt == now)
    precondition(test.status(.network, now: now) == "Receive rate unavailable")
  }
}
#endif
