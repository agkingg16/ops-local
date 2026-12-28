import AppKit
import Darwin
#if OPS_TEST
  import IOKit.ps
#endif

umask(0o077)
let arguments = Array(CommandLine.arguments.dropFirst())
do {
  _ = try StorageProfile.name(arguments: arguments)
} catch {
  fputs("Use --profile followed by one ASCII name of up to 32 letters, digits, underscores or hyphens. Start the name with a letter or digit.\n", stderr)
  exit(2)
}
// Run the release build without starting the UI, providers, history writer or sensors.
if CommandLine.arguments == [CommandLine.arguments[0], "--check-install"] {
  let bundle = Bundle.main
  let files = FileManager.default
  let docs = ["AI_SETUP", "CLAUDE_CODE", "PRIVACY", "NOTICE"]
  guard let helper = bundle.url(forAuxiliaryExecutable: "ops-sensors"),
    files.isExecutableFile(atPath: helper.path),
    bundle.url(forResource: "LICENSE", withExtension: nil) != nil,
    docs.allSatisfy({ bundle.url(forResource: $0, withExtension: "md") != nil }),
    bundle.url(forResource: "OpsLocal", withExtension: "icns") != nil
  else {
    fputs("Incomplete application bundle.\n", stderr)
    exit(1)
  }
  let scratch = files.temporaryDirectory.appendingPathComponent(
    "ops-rehearsal-\(UUID().uuidString)")
  func verify() throws {
    defer { try? files.removeItem(at: scratch) }
    let history = History(directory: scratch)
    guard history.record(["at": Int(Date().timeIntervalSince1970), "cpu": 42]),
      try history.rows(hours: 1, keys: ["cpu"]).first?["cpu"] as? Double == 42
    else { throw History.Failure.storage }
  }
  do { try verify() } catch {
    fputs("Temporary history test failed.\n", stderr)
    exit(1)
  }
  print("Ops Local bundle resources and isolated SQLite read/write passed.")
  exit(0)
}
if arguments == ["--claude-statusline"]
  || (arguments.count == 3 && arguments.first == "--profile" && arguments.last == "--claude-statusline")
{
  ClaudeStatus.capture()
  exit(0)
}
if arguments.contains("--claude-statusline") {
  fputs("Use --claude-statusline alone or after --profile NAME.\n", stderr)
  exit(2)
}
#if OPS_TEST
  if CommandLine.arguments.contains("--self-test") {
    #if OPS_TEST
      Capacity.check()
      HardwareReport.check()
      HardwareAlerts.check()
    #endif
    for (flag, expected) in [(Int32(1), "Normal"), (2, "Warning"), (4, "Critical")] {
      let level = LivePressure(rawValue: flag)!
      let fields: Fields = ["ram": 6, "ram_pct": 75, "pressure": level]
      precondition(Widget.ram.format(fields).1 == "Memory pressure · " + expected)
      precondition(MeterSelection.shared.reading(.ram, fields).spoken.contains("Memory pressure " + expected))
    }
    precondition(LivePressure(rawValue: 3) == nil)
    precondition(Widget.ram.format(["ram_pct": 99]).1.hasSuffix("Unavailable"))
    let hot = Widget.temperature.menuReading(["cpu_temp_c": 100], alternate: true)
    precondition(hot.value == "212°" && hot.label == "CPU °F" && hot.spoken.contains("Fahrenheit"))
    precondition(Widget.temperature.menuReading([:], alternate: true).value == "—")
    var power: Fields = [
      kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: true,
      kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue, kIOPSIsChargingKey: false,
      kIOPSCurrentCapacityKey: 60, kIOPSMaxCapacityKey: 80,
      kIOPSTimeToFullChargeKey: 39, kIOPSTimeToEmptyKey: 125,
    ]
    func batteryFields(_ raw: Fields) -> Fields {
      guard let power = BatteryReading(raw) else { return [:] }
      var result: Fields = ["power": power]
      result["battery"] = power.percent
      return result
    }
    func details(_ raw: Fields) -> [String: String] {
      Dictionary(uniqueKeysWithValues: Widget.battery.format(batteryFields(raw)).2)
    }
    precondition(BatteryReading(power)?.percent == 75)
    func timeMenu(_ raw: Fields) -> MenuReading {
      Widget.battery.menuReading(batteryFields(raw), alternate: true)
    }
    precondition(timeMenu(power).value == "2h 5m" && timeMenu(power).label == "Time left")
    precondition(Widget.battery.menuReading(batteryFields(power), alternate: false).value == "75%")
    precondition(details(power)["Time remaining"] == "2h 5m")
    precondition(details(power)["Power source"] == "Battery")
    power[kIOPSIsChargingKey] = true
    precondition(details(power)["Charging"] == "—" && BatteryReading(power)?.minutes == nil)
    power[kIOPSIsChargingKey] = false
    power[kIOPSPowerSourceStateKey] = kIOPSACPowerValue
    precondition(details(power)["Battery estimate"] == "Not charging")
    precondition(timeMenu(power).value == "75%" && timeMenu(power).spoken.contains("Not charging"))
    power[kIOPSIsChargingKey] = true
    precondition(details(power)["Time to full"] == "39m")
    precondition(timeMenu(power).label == "To full" && timeMenu(power).value == "39m")
    power[kIOPSTimeToFullChargeKey] = -1
    precondition(details(power)["Time to full"] == "Calculating")
    precondition(timeMenu(power).value == "75%" && timeMenu(power).spoken.contains("Calculating"))
    power[kIOPSTimeToFullChargeKey] = 0
    precondition(details(power)["Time to full"] == "0m")
    for invalid: Any in [true, -3, 4.5, Double.nan, "60", UInt64.max] {
      power[kIOPSTimeToFullChargeKey] = invalid
      precondition(details(power)["Time to full"] == "—")
    }
    power[kIOPSTimeToFullChargeKey] = 37
    power[kIOPSIsChargingKey] = 1
    precondition(details(power)["Charging"] == "—" && BatteryReading(power)?.minutes == nil)
    power[kIOPSIsChargingKey] = true
    power[kIOPSPowerSourceStateKey] = kIOPSOffLineValue
    precondition(details(power)["Power source"] == "—" && BatteryReading(power)?.minutes == nil)
    precondition(details(power)["Charging"] == "—")
    precondition(!timeMenu(power).spoken.contains("Charging"))
    power[kIOPSCurrentCapacityKey] = 81
    precondition(BatteryReading(power)?.percent == nil)
    power[kIOPSIsPresentKey] = false
    precondition(BatteryReading(power) == nil)
    power[kIOPSIsPresentKey] = true
    power[kIOPSTypeKey] = "USB accessory"
    precondition(BatteryReading(power) == nil)
    precondition(details([:])["Power source"] == "—")
    precondition(timeMenu([:]).value == "—" && timeMenu([:]).spoken == "Battery unavailable")
    let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    do {
      try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: profile) }
      let settings = MeterSelection(directory: profile)
      precondition(!settings.alternate(.battery) && settings.setAlternate(.battery, true))
      precondition(MeterSelection(directory: profile).alternate(.battery))
    } catch { fatalError("Battery menu settings check failed") }
    print("Battery direction, estimates, absent hardware and malformed readings passed")
    var a = Counters()
    var b = Counters()
    a.data[1] = (1, 1)
    b.data[1] = (2_097_153, 4_194_305)
    precondition(b.rate(from: a, seconds: 2)?.0 == 1 && b.rate(from: a, seconds: 2)?.1 == 2)
    precondition(b.rate(from: a, seconds: 15) == nil && a.rate(from: b, seconds: 2) == nil)
    b.data[2] = (0, 0)
    precondition(b.rate(from: a, seconds: 1) == nil)
    var history = LiveHistory()
    for i in 0..<130 { history.append(["at": i, "cpu": 0.0, "ram": 16.0]) }
    precondition(history.rows.count == 120 && history.rows[0].count == Widget.allCases.count + 4)
    precondition(history.rows[0][0] as? Int == 10 && history.rows[0][3] is NSNull)
    history.append(["at": 200, "battery": 91.0])
    precondition(history.rows[0][Widget.battery.chartIndex] as? Double == 91)
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ops-live-\(UUID().uuidString)")
    do {
      defer { try? FileManager.default.removeItem(at: temp) }
      try savePrivate([0, 2, 5], to: temp)
      precondition(savedWidgets(temp) == [.cpu, .ssd, .battery])
      try savePrivate([6, 7], to: temp)
      precondition(savedWidgets(temp) == [.temperature, .fans])
      for invalid: [Int] in [[], [17], [0, -1]] {
        try savePrivate(invalid, to: temp)
        precondition(savedWidgets(temp) == nil)
      }
    } catch { fatalError("configuration check failed") }
    precondition(history.rows.count == 1 && JSONSerialization.isValidJSONObject(history.rows))
    print("counter, gap, history, battery and widget settings checks passed")
    exit(0)
  }
  if CommandLine.arguments.contains("--check") {
    let sampler = Sampler()
    _ = sampler.read()
    Thread.sleep(forTimeInterval: 2)
    let sample = sampler.read()
    print("power", Widget.battery.format(sample).2.prefix(3))
    print("pressure", (sample["pressure"] as? LivePressure)?.label ?? "Unavailable")
    let keys = [
      "cpu", "ram", "total", "free", "disk", "disk_used", "read", "write", "download", "upload",
      "gpu", "battery",
    ]
    for key in keys {
      print(key, number(sample, key).map { String(format: "%.3f", $0) } ?? "missing")
    }
    exit(0)
  }
#endif
let application = NSApplication.shared
let appDelegate = LiveApp()
#if OPS_TEST
  if CommandLine.arguments.contains("--ui-test") {
    appDelegate.testLayout()
    Dashboard.testLayout()
    MainActor.assumeIsolated {
      try! DashboardPreferences.check()
      Diagnostics.check()
      QuotaDashboard.test()
      try! BackgroundCollection.test()
      UsageMetadata.test()
      GeminiSessions.test()
      AppActivity.test()
      WorkflowResults.test()
      HomeHub.test()
      var retries = 0
      let issues = LiveApp.pendingStops([("a", { retries += 1; return true }),
                                         ("b", { retries += 1; return false })])
      precondition(retries == 2 && issues == ["a"])
      ProfilePicker.test()
      try! LayoutTransfer.test()
      try! HistoryTransfer.test()
      ConversationArchive.test()
      AppUpdates.test()
      GitActivity.test()
      ActivityTimeline.test()
      ScheduledReports.test()
    }
    exit(0)
  }
#endif
let profileLock: FileHandle
do {
  try prepareStorage()
  // A second copy or a direct CLI launch can bypass Launch Services.
  // Status-line writes exit above and never take the dashboard lock.
  profileLock = try holdProfileLock(in: liveState)
} catch {
  if (error as? POSIXError)?.code == .EAGAIN {
    fputs("This Ops Local profile is already open.\n", stderr)
    exit(1)
  }
  let alert = NSAlert()
  alert.messageText = "Ops Local could not create its private storage folder"
  alert.informativeText = error.localizedDescription
  alert.runModal()
  exit(1)
}
application.delegate = appDelegate
withExtendedLifetime(profileLock) { application.run() }
