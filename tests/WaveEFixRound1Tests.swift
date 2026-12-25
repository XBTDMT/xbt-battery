import XCTest
import IOKit.ps

/// Wave E fix round 1 (`.superpowers/sdd/qa-round-1/review-E.md`): I-1 the present latch, I-2 every charge surface
/// on a Mac with no battery, I-3 the one preference gate, and the minors M-1, M-2, M-4.
@MainActor
final class WaveEFixRound1Tests: XCTestCase {

    // MARK: I-1 — a battery once read is never absent

    func testAnEmptyListAfterAReadKeepsThePresentStateAndTheLastReading() {
        let mock = MockPowerSourceReader(live: [kIOPSCurrentCapacityKey: 64, kIOPSIsChargingKey: false,
                                                kIOPSPowerSourceStateKey: kIOPSBatteryPowerValue])
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.snapshot.batteryPresence, .present)
        // The IOPS list reads empty for a moment (boot, wake): no description, no internal battery, no service.
        mock.liveDescription = nil
        mock.inventory = PowerSourceInventory(hasInternalBattery: false, providingSource: .ac, batteryService: .notFound)
        mock.fireChange()
        XCTAssertEqual(monitor.snapshot.batteryPresence, .present, "a battery cannot leave a MacBook")
        XCTAssertFalse(monitor.snapshot.hasNoBattery)
        XCTAssertEqual(monitor.snapshot.chargePercent, 64, "the last good reading is kept")
        XCTAssertEqual(monitor.snapshot.powerSource, .battery)
    }

    func testARegisteredBatteryServiceIsNeverAbsent() {
        let mock = MockPowerSourceReader(live: nil, diagnostics: nil)
        mock.inventory = PowerSourceInventory(hasInternalBattery: false, providingSource: .ac, batteryService: .found)
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.snapshot.hasNoBattery, "an empty list beside an AppleSmartBattery service is a laptop")
    }

    func testAFailedServiceLookupIsNotAbsent() {
        // Fix round 2 (review-E-fix1 m-2): the list reads whole with no internal battery, but the IORegistry lookup
        // could not run. That proves nothing: never absent.
        let mock = MockPowerSourceReader(live: nil, diagnostics: nil)
        mock.inventory = PowerSourceInventory(hasInternalBattery: false, providingSource: .ac, batteryService: .failed)
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.snapshot.hasNoBattery)
        XCTAssertNotEqual(monitor.snapshot.batteryPresence, .absent)
        // The same list with a lookup that RAN and matched nothing is the desktop: absent.
        mock.inventory = PowerSourceInventory(hasInternalBattery: false, providingSource: .ac, batteryService: .notFound)
        mock.fireChange()
        XCTAssertTrue(monitor.snapshot.hasNoBattery)
    }

    // MARK: I-2 — every charge surface on a Mac with no battery

    func testTheBannerOffersNoChargeControlOnAMacWithNoBattery() {
        for configure in [{ (i: inout PopoverBannerInputs) in i.setupRequired = true },
                          { (i: inout PopoverBannerInputs) in i.degraded = true },
                          { (i: inout PopoverBannerInputs) in
                              i.chargeProblem = true
                              i.chargeProblemMessage = ChargeStatusStrings.errorLabel(.telemetryReadFailure) }] {
            var inputs = PopoverBannerInputs()
            configure(&inputs)
            XCTAssertNotNil(PopoverBannerMapper.banner(for: inputs), "with a battery the banner still shows")
            inputs.noBattery = true
            XCTAssertNil(PopoverBannerMapper.banner(for: inputs), "no battery: no setup / read-back / telemetry banner")
        }
        var helper = PopoverBannerInputs()
        helper.noBattery = true
        helper.helperAttention = true
        helper.helperMessage = "x"
        XCTAssertNotNil(PopoverBannerMapper.banner(for: helper), "the helper banner is not charge control")
    }

    func testTheMenuShowsTheChargeGroupDisabledWithTheReason() {
        var state = QuickActionsState(chargeControlSupported: true, setupReady: true, degraded: true, limit: 80,
                                      paused: false, topUpActive: false, topUpCanCancel: false, commandInFlight: false)
        state.noBattery = true
        let items = QuickActionsMenu.build(state)
        XCTAssertEqual(items.first?.title, NowNotes.noBatteryText)
        XCTAssertEqual(items.first?.isEnabled, false)
        let limit = items.first { $0.title == "Limit" }
        XCTAssertEqual(limit?.isEnabled, false)
        XCTAssertFalse(limit?.submenu?.contains { $0.isChecked } ?? true, "no limit is checked on a Mac with no battery")
        for title in ["Pause Charging", "Top Up to 100%"] {
            let item = items.first { $0.title == title }
            XCTAssertEqual(item?.isEnabled, false, title)
            XCTAssertEqual(item?.toolTip, NowNotes.noBatteryText, title)
        }
        XCTAssertEqual(items.first { $0.title == "Keep Awake" }?.isEnabled, true, "keep-awake stays usable")
    }

    func testTheLimitRowIsADashOnAMacWithNoBattery() {
        let row = HeroStats.limitRowText(limit: 80, chargePercent: nil, onAC: true, isCharging: false, isPaused: false,
                                         readBackDegraded: true, telemetryState: .unknown, noBattery: true)
        XCTAssertEqual(row.text, "—")
        XCTAssertFalse(row.holding)
    }

    // MARK: I-3 — the one preference gate

    private func gated() -> (GatedUserDefaults, String) {
        let suite = "waveE.fix1.\(UUID().uuidString)"
        return (GatedUserDefaults(suiteName: suite)!, suite)
    }

    func testTheGateDropsEveryWriteKindAndKeepsReads() {
        let (d, suite) = gated()
        defer { d.removePersistentDomain(forName: suite) }
        d.set("before", forKey: "k")
        d.closeWrites()
        d.set("after", forKey: "k")
        d.set(1, forKey: "i"); d.set(true, forKey: "b"); d.set(1.5, forKey: "d"); d.set(Float(2), forKey: "f")
        d.set(URL(string: "https://example.com"), forKey: "u"); d.setValue("v", forKey: "kvc")
        XCTAssertEqual(d.string(forKey: "k"), "before", "reads pass through; the write after closing is dropped")
        for key in ["i", "b", "d", "f", "u", "kvc"] { XCTAssertNil(d.object(forKey: key), key) }
    }

    func testNoStoreWriteLandsAfterTheGateCloses() {
        let (d, suite) = gated()
        defer { d.removePersistentDomain(forName: suite) }
        d.closeWrites()
        AdapterLastStore(defaults: d).save(LastAdapterRecord(watts: 94, voltage_mV: 20_000, current_mA: 4_700,
                                                              activePdIndex: 3, ts: 0, ladderCount: 5))
        let glyph = GlyphPreferencesStore(defaults: d)
        glyph.displayMode = .iconAndPercent
        NotificationPreferencesStore(defaults: d).setEnabled(false, for: .fullyCharged)
        KeepAwakePresetStore(defaults: d).save(KeepAwakePreset(duration: .timed(3600), scope: .system))
        XCTAssertNil(AdapterLastStore(defaults: d).load(), "adapter.last.v1 is not written")
        XCTAssertTrue(d.persistentDomain(forName: suite)?.isEmpty ?? true, "nothing was written into the domain")
    }

    func testTheProductionStoresAllWriteThroughTheGate() throws {
        // Every production store takes `AppDefaults.shared` (the gate); nothing in app/ writes `UserDefaults.standard`
        // except the residue step's own removal, and `@AppStorage` names the gate as its store.
        // Fix round 2 (review-E-fix1 m-3): also no `UserDefaults()` / `.init()` (the same domain, ungated), no
        // `CFPreferencesSet…`, and `UserDefaults(suiteName:)` only as a NAMED test suite whose production path falls
        // back to the gate (`else { return AppDefaults.shared }`), or the render harness's own throwaway suite.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("app")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50)
        var offenders: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (n, line) in lines.enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                let suite = code.replacingOccurrences(of: "GatedUserDefaults(", with: "")
                let bad = code.contains("UserDefaults.standard") && !code.contains("removePersistentDomain")
                    || code.contains("UserDefaults = .standard") || code.contains("return .standard")
                    || code.contains("defaults: .standard") || code.contains("isOn(.standard)")
                    || (code.contains("@AppStorage(") && !code.contains("store: AppDefaults.shared"))
                    || suite.contains("UserDefaults()") || code.contains("UserDefaults.init(")
                    || code.contains("UserDefaults = .init(") || code.contains("CFPreferencesSet")
                    || (suite.contains("UserDefaults(suiteName:")
                        && !code.contains("else { return AppDefaults.shared }")
                        && file.lastPathComponent != "RenderHarness.swift")
                if bad { offenders.append("\(file.lastPathComponent):\(n + 1)") }
            }
        }
        XCTAssertEqual(offenders, [], "a store that writes past the uninstall gate")
    }

    func testHistoryRecordsNothingOnceItsWritesStop() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("waveE-fix1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var allowed = true
        let t = 1_749_600_100
        let store = HistoryStore(root: dir, now: { t }, writesAllowed: { allowed })
        try FileManager.default.removeItem(at: dir)   // the residue step removed the folder
        allowed = false
        store.ingest(HistorySample(soc: 50, watts: -5, onAC: false, state: "discharging", limit: 80,
                                   healthPct: 90, cycles: 10, maxCap_mAh: 5000))
        store.flush()
        store.runMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "the removed data folder is not recreated")
    }

    // MARK: M-2 — each list names its own cause

    func testTheSnapshotListNamesItsOwnCauseNotTheHelper() {
        XCTAssertEqual(PowerDrawersModel.snapshotCannotMeasure(lastFetch: 1, totalMillijoules: 0),
                       PowerDrawersModel.noAppEnergySentence)
        XCTAssertNil(PowerDrawersModel.snapshotCannotMeasure(lastFetch: nil, totalMillijoules: 0), "no sample yet")
        XCTAssertNil(PowerDrawersModel.snapshotCannotMeasure(lastFetch: 1, totalMillijoules: 12))
        XCTAssertFalse(PowerDrawersModel.noAppEnergySentence.contains("helper"))
        XCTAssertEqual(PowerDrawersModel.sustainedCannotMeasure(helperUnavailable: true),
                       PowerDrawersModel.helperOffSentence)
        XCTAssertEqual(PowerDrawersModel.emptyListText(sampling: false, cannotMeasure: nil, sampled: true,
                                                       nothing: PowerDrawersModel.nowNothingText),
                       PowerDrawersModel.nowNothingText)
    }

    // MARK: M-4 — VoiceOver matches the Day row

    func testDayRowVoiceOverSaysDashWithNoBattery() {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let day0 = 1_749_600_000
        let rows = stride(from: day0 + 60, to: day0 + 660, by: 60).map {
            ChargePoint(ts: $0, soc: nil, watts: nil, onAC: true, state: "ac", limit: nil)
        }
        let row = try! XCTUnwrap(HistoryMetrics.dayRows(raw: rows, agg: [:], now: day0 + 700, calendar: utc, days: 1).last)
        XCTAssertTrue(DayPageModel.rowAXValue(row, noBattery: true).contains("— awake on battery"))
        XCTAssertTrue(DayPageModel.rowAXValue(row).contains("0h awake on battery"))
    }
}
