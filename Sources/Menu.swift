import AppKit
import Combine
import ServiceManagement
#if OPS_TEST
  import IOKit.ps
#endif

// Widget IDs are stable across app updates.
// A malformed, empty, or future configuration must not hide the entire menu.
func savedWidgets(_ file: URL) -> Set<Widget>? {
  guard let meta = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
    meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize, size > 0, size <= 1024,
    let bytes = try? Data(contentsOf: file),
    let ids = try? JSONDecoder().decode([Int].self, from: bytes),
    !ids.isEmpty, ids.allSatisfy({ Widget(rawValue: $0) != nil })
  else { return nil }
  return Set(ids.compactMap { Widget(rawValue: $0) })
}

// Both the launch guide and the AppKit menu use the same local selection.
// Publish only after the atomic write succeeds, so a failure leaves a working menu.
final class MeterSelection: ObservableObject {
  static let defaults: Set<Widget> = [.cpu, .ram, .ssd]
  static let shared = MeterSelection(directory: liveState)
  @Published private(set) var visible: Set<Widget>
  @Published private(set) var display: [String: Bool]
  var iconOnly: Bool { display["iconOnly"] == true }
  @Published private(set) var saveFailed = false
  var didChange: (() -> Void)?
  private let config: URL
  private let displayConfig: URL

  init(directory: URL) {
    config = directory.appendingPathComponent("widgets.json")
    visible = savedWidgets(config) ?? Self.defaults
    // Keep the existing widget array readable by previous builds.
    displayConfig = directory.appendingPathComponent("menu-display.json")
    if let meta = try? displayConfig.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
       meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize, size <= 1024,
       let data = try? Data(contentsOf: displayConfig),
       let settings = try? JSONDecoder().decode([String: Bool].self, from: data) {
      display = settings
    } else {
      display = [:]
    }
  }

  @discardableResult func setIconOnly(_ compact: Bool) -> Bool {
    setDisplay("iconOnly", compact)
  }

  private func setDisplay(_ key: String, _ enabled: Bool) -> Bool {
    var next = display
    next[key] = enabled
    do {
      try savePrivate(next, to: displayConfig)
    } catch {
      saveFailed = true
      return false
    }
    saveFailed = false
    display = next
    didChange?()
    return true
  }

  @discardableResult func setAlternate(_ widget: Widget, _ alternate: Bool) -> Bool {
    guard let option = widget.displayOption else { return false }
    return setDisplay(option.key, alternate)
  }

  func alternate(_ widget: Widget) -> Bool {
    guard let option = widget.displayOption else { return false }
    return display[option.key] == true
  }

  func reading(_ widget: Widget, _ samples: Fields) -> MenuReading {
    let current = widget.menuReading(samples, alternate: alternate(widget))
    guard widget == .ram else { return current }
    let pressure = (samples["pressure"] as? LivePressure)?.label ?? "Unavailable"
    return MenuReading(label: current.label, value: current.value,
      spoken: current.spoken + " · Memory pressure " + pressure)
  }

  func compactLabel(_ samples: Fields) -> String {
    let readings = Widget.allCases.filter(visible.contains).map { reading($0, samples).spoken }
    return (["Ops Local"] + readings).joined(separator: " · ")
  }

  func compactTarget(selected: Int) -> Widget {
    if let selected = Widget(rawValue: selected), visible.contains(selected) { return selected }
    return Widget.allCases.first(where: visible.contains) ?? .cpu
  }

  func enabled(_ widget: Widget) -> Bool {
    visible.count > 1 || !visible.contains(widget)
  }

  @discardableResult func select(_ next: Set<Widget>) -> Bool {
    guard !next.isEmpty else { return false }
    do {
      try savePrivate(next.map(\.rawValue).sorted(), to: config)
    } catch {
      saveFailed = true
      return false
    }
    saveFailed = false
    visible = next
    didChange?()
    return true
  }
}

final class LiveApp: NSObject, NSApplicationDelegate, NSPopoverDelegate {
  private let store = LiveStore()
  private let popover = NSPopover()
  private let controller = NSViewController()
  private let detail = DetailView(frame: NSRect(x: 18, y: 50, width: 380, height: 338))
  private let configure = NSButton(title: "Menu bar…", target: nil, action: nil)
  private let freshness = NSTextField(labelWithString: "")
  private let footer = NSTextField(labelWithString: "")
  private var keyboard: Any?
  private var clock: Timer?
  private var expiration: Timer?
  private static func current(_ row: Fields, at now: TimeInterval) -> Bool {
    guard let stamp = number(row, "at"), stamp > 0 else { return false }
    return (0..<10).contains(now - stamp)
  }
  private var anchor: Widget?
  private let formatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .medium
    f.dateStyle = .none
    return f
  }()
  private let tabs = NSSegmentedControl(
    labels: Widget.allCases.map { $0.label }, trackingMode: .selectOne, target: nil, action: nil)
  private var items = [Widget: NSStatusItem]()
  private var compactItem: NSStatusItem?
  private let meters = MeterSelection.shared
  private var samples = Fields()
  private func buildPanel() {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 416, height: 478))
    controller.view = view
    let title = NSTextField(labelWithString: "Ops Local")
    title.font = .systemFont(ofSize: 15, weight: .semibold)
    title.frame = NSRect(x: 18, y: 441, width: 75, height: 22)
    view.addSubview(title)
    freshness.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    freshness.frame = NSRect(x: 97, y: 442, width: 174, height: 18)
    view.addSubview(freshness)
    configure.target = self
    configure.action = #selector(settings(_:))
    configure.image = NSImage(
      systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
    configure.imagePosition = .imageLeading
    configure.frame = NSRect(x: 277, y: 437, width: 124, height: 30)
    configure.bezelStyle = .rounded
    configure.toolTip = "Choose visible meters (⌘,)"
    configure.setAccessibilityLabel("Choose menu bar items")
    view.addSubview(configure)

    tabs.target = self
    tabs.action = #selector(changeTab(_:))
    tabs.controlSize = .regular
    tabs.segmentStyle = .rounded
    tabs.setAccessibilityLabel("Resource details")
    for widget in Widget.allCases {
      tabs.setToolTip(widget.title, forSegment: widget.rawValue)
    }
    // Fixed segment widths avoid AppKit expanding past the desired
    // insets for labels with different intrinsic sizes.
    for widget in Widget.allCases {
      tabs.setWidth(46, forSegment: widget.rawValue)
    }
    tabs.sizeToFit()
    tabs.setFrameOrigin(
      NSPoint(
        x: round((view.bounds.width - tabs.frame.width) / 2),
        y: round(412 - tabs.frame.height / 2)))
    view.addSubview(tabs)
    view.addSubview(detail)
    let divider = NSBox()
    divider.boxType = .separator
    divider.frame = NSRect(x: 18, y: 48, width: 380, height: 1)
    view.addSubview(divider)
    let open = NSButton(title: "Open dashboard", target: self, action: #selector(openStats))
    open.image = NSImage(systemSymbolName: "arrow.up.right", accessibilityDescription: nil)
    open.imagePosition = .imageTrailing
    open.bezelStyle = .rounded
    open.frame = NSRect(x: 239, y: 8, width: 162, height: 32)
    open.toolTip = "Open history for this chart (⌘O)"
    view.addSubview(open)
    footer.stringValue = "⌥← / ⌥→  Inspect chart"
    footer.toolTip = DetailView.chartHelp
    footer.font = .systemFont(ofSize: 11.5)
    footer.textColor = .secondaryLabelColor
    footer.frame = NSRect(x: 18, y: 14, width: 212, height: 19)
    view.addSubview(footer)
    popover.contentViewController = controller
    popover.behavior = .transient
    popover.delegate = self
  }

  // Shortcuts only apply to this popover. Never intercept typing in other apps.
  func popoverDidShow(_ notification: Notification) {
    updateProcessDemand(visible: true)
    controller.view.window?.makeFirstResponder(tabs)
    if let keyboard { NSEvent.removeMonitor(keyboard) }
    keyboard = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.popover.isShown, event.window === self.controller.view.window else {
        return event
      }
      let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
      if modifiers == .command {
        switch event.charactersIgnoringModifiers {
        case ",":
          self.settings(self.configure)
          return nil
        case "o":
          self.openStats()
          return nil
        default:
          if let digit = Int(event.charactersIgnoringModifiers ?? ""),
            (1...Widget.allCases.count).contains(digit)
          {
            self.tabs.selectedSegment = digit - 1
            self.refreshPanel()
            return nil
          }
        }
      }
      if modifiers == .option && (event.keyCode == 123 || event.keyCode == 124) {
        self.detail.inspect(step: event.keyCode == 123 ? -1 : 1)
        self.showChartHelp()
        return nil
      }
      if modifiers.isEmpty && event.keyCode == 53 {
        if self.detail.inspected != nil {
          self.detail.endInspection()
          self.showChartHelp()
        } else {
          self.popover.close()
        }
        return nil
      }
      return event
    }
    clock?.invalidate()
    clock = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
      self?.showAge()
    }
  }
  func popoverDidClose(_ notification: Notification) {
    updateProcessDemand(visible: false)
    detail.data = samples
    detail.update()
    if let keyboard {
      NSEvent.removeMonitor(keyboard)
      self.keyboard = nil
    }
    clock?.invalidate()
    clock = nil
    anchor = nil
    detail.endInspection()
    showChartHelp()
  }
  private func showChartHelp() {
    footer.stringValue = detail.inspected == nil ? "⌥← / ⌥→  Inspect chart" : "Esc  Return to live"
  }
  private func showAge() {
    guard let stamp = number(samples, "at") else {
      freshness.stringValue = "Waiting for data"
      freshness.textColor = .secondaryLabelColor
      return
    }
    let time = Date(timeIntervalSince1970: stamp)
    let stale = !Self.current(samples, at: Date().timeIntervalSince1970)
    freshness.stringValue = (stale ? "Delayed · " : "Updated ") + formatter.string(from: time)
    freshness.textColor = stale ? .systemOrange : .secondaryLabelColor
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
      QuotaDashboard.start()
      BackgroundCollection.shared.start()
      UsageMetadata.start()
      GeminiSessions.start()
      AppActivity.start()
      WorkflowResults.start()
      ScheduledReports.start()
      NotificationCenter.default.addObserver(self, selector: #selector(gitSelectionChanged(_:)),
        name: Notification.Name("opsLocalGitSelectionChanged"), object: nil)
      AppUpdates.shared.start()
    }
    meters.didChange = { [weak self] in
      guard let self else { return }
      if self.popover.isShown { self.popover.close() }
      self.applyItems()
    }
    buildPanel()
    applyItems()
    store.start { [weak self] row in self?.update(row) }
    if Onboarding.needsQuickStart() || ProcessInfo.processInfo.environment["OPS_LOCAL_OPEN_HOME"] == "1" { Dashboard.show(metric: .cpu, home: true) }
  }
  private func applyItems() {
    if meters.iconOnly {
      for item in items.values { NSStatusBar.system.removeStatusItem(item) }
      items.removeAll()
      if compactItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        compactItem = item
        if profileName == nil { item.autosaveName = "OpsLocal-Compact" }
        if let button = item.button {
          button.target = self
          button.action = #selector(show(_:))
          button.sendAction(on: [.leftMouseUp, .rightMouseUp])
          button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)
          button.imagePosition = .imageOnly
          button.setAccessibilityHelp("Open resource details. Right-click for menu bar settings.")
        }
      }
      refreshItems()
      return
    }
    if let compactItem {
      NSStatusBar.system.removeStatusItem(compactItem)
      self.compactItem = nil
    }
    for widget in Widget.allCases.reversed() {
      if !meters.visible.contains(widget) {
        if let item = items.removeValue(forKey: widget) {
          NSStatusBar.system.removeStatusItem(item)
        }
        continue
      }
      if items[widget] != nil { continue }
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      if profileName == nil { item.autosaveName = "OpsLocal-" + widget.label }
      items[widget] = item
      guard let button = item.button else { continue }
      button.target = self
      button.action = #selector(show(_:))
      button.tag = widget.rawValue
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      button.imagePosition = .imageOnly
    }
    refreshItems()
  }
  private func refreshItems() {
    let prefix = profileName.map { "Profile \($0) · " } ?? ""
    let current = Self.current(samples, at: Date().timeIntervalSince1970)
    let data = current ? samples : [:]
    let state = samples.isEmpty ? "Waiting for data" : "Readings delayed"
    if let button = compactItem?.button {
      let label = prefix + (current ? meters.compactLabel(data) : "Ops Local · " + state)
      if button.toolTip != label {
        button.toolTip = label
        button.setAccessibilityLabel(label)
      }
      return
    }
    for (widget, item) in items {
      let reading = meters.reading(widget, data)
      let description = prefix + "Ops Local · " + (current ? reading.spoken : widget.title + " · " + state)
      guard let button = item.button, button.toolTip != description else { continue }
      button.image = miniImage(widget, reading.value, label: reading.label)
      button.toolTip = description
      button.setAccessibilityLabel(description)
      button.setAccessibilityHelp("Open resource details. Right-click for menu bar settings.")
    }
  }
  private func update(_ row: Fields) {
    samples = row
    expiration?.invalidate()
    let now = Date().timeIntervalSince1970
    let current = Self.current(row, at: now)
    if current, let stamp = number(row, "at") {
      // Invalidate old readings even when the sampler stops delivering updates.
      let timer = Timer(fire: Date(timeIntervalSince1970: stamp + 10), interval: 0, repeats: false) { [weak self] _ in
        self?.refreshItems()
        self?.showAge()
      }
      expiration = timer
      RunLoop.main.add(timer, forMode: .common)
    }
    MainActor.assumeIsolated {
      Diagnostics.shared.update(row)
      #if !OPS_TEST
      HardwareAlerts.shared.update(row)
      #endif
      AIWindow.update(cpu: current ? number(row, "cpu") : nil, ram: current ? number(row, "ram") : nil, measuredAt: number(row, "at") ?? 0)
    }
    refreshItems()
    if popover.isShown { refreshPanel() }
  }
  private func updateProcessDemand(visible: Bool) {
    let tab = Widget(rawValue: tabs.selectedSegment) ?? .cpu
    let enabled = visible && (tab == .cpu || tab == .ram)
    store.setProcessDemand(enabled)
    if !enabled { samples = LiveStore.withoutRankings(samples) }
  }
  private func refreshPanel() {
    updateProcessDemand(visible: popover.isShown)
    detail.widget = Widget(rawValue: tabs.selectedSegment) ?? .cpu
    tabs.setAccessibilityLabel("Resource details · " + detail.widget.title)
    detail.data = samples
    detail.update()
    showChartHelp()
    showAge()
  }
  @objc private func show(_ button: NSStatusBarButton) {
    if button === compactItem?.button {
      button.tag = meters.compactTarget(selected: tabs.selectedSegment).rawValue
    }
    if NSApp.currentEvent?.type == .rightMouseUp ||
      NSApp.currentEvent?.modifierFlags.contains(.control) == true {
      popover.close()
      tabs.selectedSegment = button.tag
      settings(button)
      return
    }
    if popover.isShown {
      let sameAnchor = anchor?.rawValue == button.tag
      popover.close()
      if sameAnchor { return }
    }
    anchor = Widget(rawValue: button.tag)
    tabs.selectedSegment = button.tag
    refreshPanel()
    popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
  }
  @objc private func changeTab(_ sender: NSSegmentedControl) { refreshPanel() }
  @objc private func settings(_ sender: NSButton) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.addItem(.sectionHeader(title: profileName.map { "Ops Local · Profile \($0)" } ?? "Ops Local · Default profile"))
    let compact = NSMenuItem(title: "Icon only", action: #selector(toggleCompact), keyEquivalent: "")
    compact.state = meters.iconOnly ? .on : .off
    compact.target = self
    menu.addItem(compact)
    let formats = NSMenuItem(title: "Meter readings", action: nil, keyEquivalent: "")
    formats.submenu = readingChoices()
    menu.addItem(formats)
    menu.addItem(.separator())
    menu.addItem(.sectionHeader(title: meters.iconOnly ? "Show on hover · choose at least one" : "Show in menu bar · choose at least one"))
    for widget in Widget.allCases {
      let item = NSMenuItem(title: widget.title, action: #selector(toggle(_:)), keyEquivalent: "")
      item.image = NSImage(systemSymbolName: widget.symbol, accessibilityDescription: nil)
      item.tag = widget.rawValue
      item.target = self
      item.state = meters.visible.contains(widget) ? .on : .off
      item.isEnabled = meters.enabled(widget)
      menu.addItem(item)
    }
    menu.addItem(.separator())
    let open = NSMenuItem(title: "Open dashboard", action: #selector(openStats), keyEquivalent: "")
    open.target = self
    menu.addItem(open)
    for (name, action) in [("Profiles…", #selector(profileWindow)),
                           ("Dashboard layouts…", #selector(layoutWindow)),
                           ("Transfer hardware history…", #selector(historyFiles)),
                           ("Timeline…", #selector(timelineWindow)),
                           ("Git activity…", #selector(gitWindow)),
                           ("Reports…", #selector(reportsWindow)),
                           ("Customize dashboard…", #selector(customizeDashboard)),
                           ("Diagnostics…", #selector(diagnosticsWindow)),
                           ("Hardware alerts…", #selector(alertWindow)),
                           ("AI usage…", #selector(quotaWindow)),
                           ("Pill settings…", #selector(pillWindow)),
                           ("Automatic checks…", #selector(collectionWindow)),
                           ("Session activity…", #selector(sessionWindow)),
                           ("Gemini CLI sessions…", #selector(geminiSessionsWindow)),
                           ("Conversation archive…", #selector(archiveWindow)),
                           ("App activity…", #selector(appWindow)),
                           ("Workflow results…", #selector(resultsWindow)),
                           (MainActor.assumeIsolated { AppUpdates.shared.menuTitle }, #selector(updateWindow))] {
      let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
      item.target = self
      menu.addItem(item)
    }
    if profileName == nil {
      let login = NSMenuItem(
        title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
      login.target = self
      login.state = SMAppService.mainApp.status == .enabled ? .on : .off
      menu.addItem(login)
    }
    let quit = NSMenuItem(
      title: profileName.map { "Quit Ops Local · \($0)" } ?? "Quit Ops Local", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    quit.target = NSApp
    menu.addItem(quit)
    menu.popUp(
      positioning: nil,
      at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY : sender.bounds.minY), in: sender)
  }
  @objc private func timelineWindow() { MainActor.assumeIsolated { ActivityTimeline.show() } }
  @objc private func gitWindow() { MainActor.assumeIsolated { GitActivity.show() } }
  @objc private func reportsWindow() { MainActor.assumeIsolated { ScheduledReports.show() } }
  @objc private func gitSelectionChanged(_ note: Notification) {
    Task { @MainActor in ActivityTimeline.historyCleared() }
  }
  @objc private func customizeDashboard() { MainActor.assumeIsolated { DashboardPreferences.shared.show() } }
  @objc private func diagnosticsWindow() { MainActor.assumeIsolated { Diagnostics.shared.show() } }
  @objc private func alertWindow() { MainActor.assumeIsolated { HardwareAlerts.shared.show() } }
  @objc private func pillWindow() { MainActor.assumeIsolated { QuotaDashboard.showPillSettings() } }
  @objc private func collectionWindow() { MainActor.assumeIsolated { BackgroundCollection.shared.show() } }
  @objc private func resultsWindow() { MainActor.assumeIsolated { WorkflowResults.show() } }
  @objc private func historyFiles() { MainActor.assumeIsolated { HistoryTransfer.show() } }
  @objc private func layoutWindow() { MainActor.assumeIsolated { LayoutTransfer.show() } }
  @objc private func profileWindow() { MainActor.assumeIsolated { ProfilePicker.show() } }
  @objc private func appWindow() { MainActor.assumeIsolated { AppActivity.show() } }
  @objc private func archiveWindow() { MainActor.assumeIsolated { ConversationArchive.show() } }
  @objc private func geminiSessionsWindow() { MainActor.assumeIsolated { GeminiSessions.show() } }
  @objc private func sessionWindow() { MainActor.assumeIsolated { UsageMetadata.show() } }
  @objc private func quotaWindow() { MainActor.assumeIsolated { QuotaDashboard.show() } }
  @objc private func updateWindow() { MainActor.assumeIsolated { AppUpdates.shared.show() } }

  private func readingChoices() -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for widget in Widget.allCases {
      guard let option = widget.displayOption else { continue }
      menu.addItem(.sectionHeader(title: widget.title))
      for (index, name) in [option.standard, option.alternate].enumerated() {
        let item = NSMenuItem(title: name, action: #selector(chooseReading(_:)), keyEquivalent: "")
        item.target = self
        item.tag = widget.rawValue
        item.representedObject = index == 1
        item.state = meters.alternate(widget) == (index == 1) ? .on : .off
        menu.addItem(item)
      }
    }
    return menu
  }

  @objc private func chooseReading(_ sender: NSMenuItem) {
    guard let widget = Widget(rawValue: sender.tag), let alternate = sender.representedObject as? Bool else { return }
    if !meters.setAlternate(widget, alternate) { NSSound.beep() }
  }

  @objc private func toggleCompact() {
    if !meters.setIconOnly(!meters.iconOnly) { NSSound.beep() }
  }
  @objc private func toggle(_ sender: NSMenuItem) {
    guard let widget = Widget(rawValue: sender.tag) else { return }
    guard meters.enabled(widget) else { return }
    if !meters.select(meters.visible.symmetricDifference([widget])) {
      NSSound.beep()
      freshness.stringValue = "Unable to save settings"
      freshness.textColor = .systemRed
      fputs("Could not save menu choices\n", stderr)
    }
  }
  @objc private func toggleLogin() {
    guard profileName == nil else { return }
    let service = SMAppService.mainApp
    do {
      switch service.status {
      case .enabled: try service.unregister()
      case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
      default:
        try service.register()
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
      }
    } catch {
      let alert = NSAlert()
      alert.messageText = "Could not update Open at Login"
      alert.informativeText =
        "Move Ops Local to Applications and check Login Items in System Settings."
      alert.runModal()
    }
  }
  @MainActor static func pendingStops(_ retries: [(String, @MainActor () -> Bool)]) -> [String] {
    retries.compactMap { label, retry in retry() ? label : nil }
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    MainActor.assumeIsolated {
      var quitting = false
      defer {
        if !quitting {
          AppActivity.cancelQuit()
          GitActivity.cancelQuit()
          ScheduledReports.cancelQuit()
        }
      }
      let pending = Self.pendingStops([
        ("Automatic checks", BackgroundCollection.retryPendingOptOut),
        ("Quota history", QuotaDashboard.retryPendingOptOut),
        ("Session activity", UsageMetadata.retryPendingOptOut),
        ("Gemini CLI sessions", GeminiSessions.retryPendingOptOut),
        ("App activity", AppActivity.retryPendingOptOut),
        ("Workflow results", WorkflowResults.retryPendingOptOut),
        ("Git folders", GitActivity.retryPendingOptOut),
        ("Reports", ScheduledReports.retryPendingOptOut),
        ("Software updates", AppUpdates.retryPendingOptOut)
      ])
      if !pending.isEmpty {
        let alert = NSAlert()
        alert.messageText = "Some privacy changes couldn’t be saved"
        let profile = profileName.map { "Profile “\($0)”" } ?? "Default profile"
        alert.informativeText = profile + " · " + pending.joined(separator: ", ") +
          ". Previous settings may resume when you reopen this profile. Keep the app open to retry saving."
        alert.addButton(withTitle: "Keep open")
        alert.addButton(withTitle: "Quit anyway")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
      }
      guard ConversationArchive.allowQuit() else { return .terminateCancel }
      quitting = true
      QuotaProcess.shutdown()
      return .terminateNow
    }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    openStats()
    return true
  }

  @objc private func openStats() {
    let selected = Widget(rawValue: tabs.selectedSegment) ?? .cpu
    popover.close()
    Dashboard.show(metric: selected, home: true)
  }
  #if OPS_TEST
    func testLayout() {
      Sampler.testProcessDemand()
      let stale: Fields = ["top_cpu": [["name": "Synthetic"]], "top_ram": [Fields](), "cpu": 12]
      let filtered = LiveStore.withoutRankings(stale)
      precondition(filtered.count == 1 && filtered["cpu"] as? Int == 12)
      buildPanel()
      precondition(!Self.current([:], at: 100))
      precondition(!Self.current(["at": 101], at: 100))
      precondition(Self.current(["at": 91], at: 100))
      precondition(!Self.current(["at": 90], at: 100))
      let test: Fields = [
        "at": Int(Date().timeIntervalSince1970),
        "cpu": 34.2, "ram": 32.0, "ram_pct": 50.0, "disk_used": 75.0, "free": 512.0,
        "battery": 80, "battery_health_pct": 97.2,
        "power": BatteryReading([
          kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: true,
          kIOPSCurrentCapacityKey: 80, kIOPSMaxCapacityKey: 100,
          kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue,
          kIOPSIsChargingKey: false, kIOPSTimeToEmptyKey: 197,
        ])!,
        "battery_cycle_count": 30,
        "download": 1023.9, "upload": 1.04, "fan_count": 2, "fan1_rpm": 1270, "fan2_rpm": 1288,
        "cpu_temp_c": 92,
        "history": [[1, 34.2, 32, 512, 10, 50, 80, 61, 1240] as [Any]],
      ]
      update(test)
      let choices = readingChoices()
      precondition(choices.items.filter { $0.state == .on }.count == 5)
      let estimate = Widget.battery.menuReading(test, alternate: true)
      precondition(estimate.label == "Time left" && estimate.value == "3h 17m")
      precondition(estimate.spoken.contains("80%") && estimate.spoken.contains("Time remaining 3h 17m"))
      precondition(miniImage(.battery, estimate.value, label: estimate.label).size.width >= 60)
      for widget in Widget.allCases {
        tabs.selectedSegment = widget.rawValue
        refreshPanel()
        precondition(detail.widget == widget)
        precondition(tabs.toolTip(forSegment: widget.rawValue) == widget.title)
        precondition(!tabs.frame.intersects(detail.frame))
        precondition(widget.format(test).2.count <= 7)
        let text = widget.mini(test)
        let textWidth = (text as NSString).size(withAttributes: [
          .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        ]).width
        precondition(textWidth <= miniImage(widget, text).size.width)
        precondition(miniImage(widget, widget.mini(test)).tiffRepresentation != nil)
        precondition(controller.view.bounds.contains(detail.frame))
        let image = detail.bitmapImageRepForCachingDisplay(in: detail.bounds)!
        detail.cacheDisplay(in: detail.bounds, to: image)
        precondition(image.pixelsWide >= 354)
      }
      tabs.selectedSegment = Widget.network.rawValue
      samples["history"] = [
        [100, 34, 32, 512, 10, 50, 80, 61, 1240, 2, 55, 1288] as [Any],
        [102, 34, 32, 512, 10, NSNull(), 80, 61, 1240, 3, 56, 1288] as [Any],
        [104, 35, 33, 512, 11, 51, 80, 62, 1241, 4, 57, 1289] as [Any],
      ]
      refreshPanel()
      detail.inspect(step: -1)
      precondition(detail.inspected == 102)
      precondition(detail.inspectionText?.contains("Received No sample") == true)
      precondition(detail.inspectionText?.contains("Sent 3.0 MiB/s") == true)
      precondition(detail.accessibilityValue() as? String == detail.inspectionText)
      detail.inspect(step: -1)
      detail.inspect(step: -1)
      precondition(detail.inspected == 100)
      tabs.selectedSegment = Widget.cpu.rawValue
      refreshPanel()
      precondition(detail.inspected == nil && detail.accessibilityValue() == nil)
      if let directory = ProcessInfo.processInfo.environment["OPS_LOCAL_MENU_PREVIEWS"] {
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
          detail.appearance = NSAppearance(named: appearance)
          for metric in Widget.allCases {
            tabs.selectedSegment = metric.rawValue
            refreshPanel()
            if metric == .network { detail.inspect(step: -1) }
            guard let image = detail.bitmapImageRepForCachingDisplay(in: detail.bounds) else {
              fatalError("Could not allocate a synthetic menu preview")
            }
            detail.cacheDisplay(in: detail.bounds, to: image)
            guard let png = image.representation(using: .png, properties: [:]) else {
              fatalError("Could not encode a synthetic menu preview")
            }
            do {
              try png.write(
                to: output.appendingPathComponent("\(name)-\(metric.rawValue).png"),
                options: .withoutOverwriting)
            } catch { fatalError("Could not save a synthetic menu preview") }
          }
        }
      }
      print("Rendered eight detail pages and verified keyboard chart inspection")
    }
  #endif
}
