import XCTest
import IOKit.ps
import AppKit

/// Fix wave E (VM live test 2026-12-24, the owner's QA ask): "absence is not a fact" on a Mac with no battery and an
/// unapproved helper. Each test names its item (F1…F13 in `.superpowers/sdd/qa-round-1/brief-E.md`).
@MainActor
final class WaveEAbsenceTests: XCTestCase {

    // MARK: F1 — the Time text reads the three-state source

    func testTimeTextIsADashWhenThePowerSourceIsUnread() {
        XCTAssertEqual(HeroStats.timeText(onAC: nil, chargePercent: 40, limit: 80, amperageMilliamps: nil,
                                          fullChargeCapacity_mAh: nil, minutesToEmpty: 90), "—",
                       "an unread source is neither 'on battery' nor 'on power'")
    }

    func testTimeTextOnAMacWithNoBattery() {
        XCTAssertEqual(HeroStats.timeText(onAC: true, chargePercent: nil, limit: nil, amperageMilliamps: nil,
                                          fullChargeCapacity_mAh: nil, minutesToEmpty: nil, noBattery: true),
                       HeroStats.onPowerNoBattery)
        XCTAssertEqual(HeroStats.timeText(onAC: false, chargePercent: nil, limit: nil, amperageMilliamps: nil,
                                          fullChargeCapacity_mAh: nil, minutesToEmpty: nil, noBattery: true), "—")
    }

    func testHistoryWritesNoChargeRowForAnUnreadSource() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("waveE-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = 1_749_600_100
        let store = HistoryStore(root: dir, now: { t })
        store.ingest(HistorySample(soc: 50, watts: -5, onAC: nil, state: "discharging", limit: 80,
                                   healthPct: nil, cycles: nil, maxCap_mAh: nil))
        store.flush()
        XCTAssertTrue(store.series(range: (t - 100)...(t + 86_400)).isEmpty,
                      "an unread source must not be recorded as on battery")
    }

    // MARK: F13 — a Mac that positively reads as having no battery

    func testMonitorMarksABatteryAbsentOnlyWhenTheInventorySaysSo() {
        let mock = MockPowerSourceReader(live: nil, diagnostics: nil)
        mock.inventory = PowerSourceInventory(hasInternalBattery: false, providingSource: .ac, batteryService: .notFound)
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.snapshot.batteryPresence, .absent)
        XCTAssertTrue(monitor.snapshot.hasNoBattery)
        XCTAssertEqual(monitor.snapshot.onAC, true, "a desktop on AC reads as on power")
        XCTAssertNil(monitor.snapshot.chargePercent)
    }

    func testAFailedReadIsUnreadNotAbsent() {
        let mock = MockPowerSourceReader(live: nil, diagnostics: nil)   // inventory nil: the read failed
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.snapshot.batteryPresence, .unread)
        XCTAssertFalse(monitor.snapshot.hasNoBattery)
        XCTAssertNil(monitor.snapshot.onAC, "a failed read claims no source")
    }

    func testAnInventoryWithABatteryKeepsThePresentState() {
        let mock = MockPowerSourceReader(live: nil, diagnostics: nil)
        mock.inventory = PowerSourceInventory(hasInternalBattery: true, providingSource: .battery, batteryService: .found)
        let monitor = BatteryMonitor(reader: mock)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertFalse(monitor.snapshot.hasNoBattery, "a battery that failed one read is not absent")
    }

    func testProvidingSourceMapping() {
        XCTAssertEqual(BatteryTelemetryParser.providingSource(kIOPSACPowerValue), .ac)
        XCTAssertEqual(BatteryTelemetryParser.providingSource(kIOPSBatteryPowerValue), .battery)
        XCTAssertEqual(BatteryTelemetryParser.providingSource(nil), .unknown)
        XCTAssertEqual(BatteryTelemetryParser.providingSource(kIOPSOffLineValue), .unknown)
    }

    func testTheNoBatteryNoteIsThePlainSentence() {
        XCTAssertEqual(NowNotes.noBatteryText, "This Mac has no battery.")
    }

    // MARK: F2 — the menu-bar placeholder is a neutral outline, not a full battery

    func testPlaceholderIsATemplateOutlineWithAnEmptyInterior() throws {
        let image = MenuBarBatteryIcon.placeholderImage()
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.accessibilityDescription, "Battery, charge unknown")
        var rect = NSRect(origin: .zero, size: image.size)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: cg)
        // The body's centre: a full battery is filled there; the placeholder is not.
        let centre = rep.colorAt(x: rep.pixelsWide * 45 / 100, y: rep.pixelsHigh / 2)
        XCTAssertLessThan(centre?.alphaComponent ?? 0, 0.05, "the placeholder's interior must stay empty")
    }

    // MARK: F3 — the app lists with the helper off

    func testAppListSaysTheHelperIsOff() {
        XCTAssertEqual(PowerDrawersModel.emptyListText(sampling: false, cannotMeasure: PowerDrawersModel.sustainedCannotMeasure(helperUnavailable: true), sampled: false,
                                                       nothing: PowerDrawersModel.energyNothingText),
                       "Can't measure apps — the energy helper is off.")
        XCTAssertEqual(PowerDrawersModel.emptyListText(sampling: true, cannotMeasure: PowerDrawersModel.sustainedCannotMeasure(helperUnavailable: true), sampled: false,
                                                       nothing: PowerDrawersModel.energyNothingText),
                       "Sampling…", "a sample in progress says so first")
        XCTAssertEqual(PowerDrawersModel.emptyListText(sampling: false, cannotMeasure: nil, sampled: false,
                                                       nothing: PowerDrawersModel.energyNothingText),
                       PowerDrawersModel.notSampledSentence, "no sample is not 'nothing used energy'")
        XCTAssertEqual(PowerDrawersModel.emptyListText(sampling: false, cannotMeasure: nil, sampled: true,
                                                       nothing: PowerDrawersModel.energyNothingText),
                       PowerDrawersModel.energyNothingText)
    }

    // MARK: F4 — "—" where nothing was measured

    private let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    private let day0 = 1_749_600_000   // a UTC midnight

    func testTodayWithNoRecordIsADash() {
        let t = HistoryMetrics.todayAccount(raw: [], now: day0 + 3600, calendar: utc)
        XCTAssertFalse(t.awakeRecorded)
        XCTAssertFalse(t.whRecorded)
        XCTAssertEqual(NowTodayText.awakeSplit(t), "—")
        XCTAssertNil(NowTodayText.wh(t))
        XCTAssertEqual(NowTodayText.awakeSplit(nil), "—")
    }

    func testTodayOnPowerWithNoWattsKeepsTheTimeButNotTheWh() {
        let rows = stride(from: day0 + 60, to: day0 + 660, by: 60).map {
            ChargePoint(ts: $0, soc: nil, watts: nil, onAC: true, state: "ac", limit: nil)
        }
        let t = HistoryMetrics.todayAccount(raw: rows, now: day0 + 700, calendar: utc)
        XCTAssertTrue(t.awakeRecorded)
        XCTAssertFalse(t.whRecorded, "no watts reading is no Wh, not 0 Wh")
        XCTAssertNil(NowTodayText.wh(t))
        XCTAssertEqual(NowTodayText.awakeSplit(t, noBattery: true), "9 m on power",
                       "a Mac with no battery has no time on battery to count")
        XCTAssertEqual(NowTodayText.awakeSplit(t), "0 m on battery · 9 m on power", "a recorded 0 stays 0")
    }

    func testMeasuredTodayShowsItsFigures() {
        let rows = stride(from: day0 + 60, to: day0 + 3660, by: 60).map {
            ChargePoint(ts: $0, soc: 50, watts: -10, onAC: false, state: "discharging", limit: 80)
        }
        let t = HistoryMetrics.todayAccount(raw: rows, now: day0 + 3700, calendar: utc)
        XCTAssertTrue(t.whRecorded)
        XCTAssertEqual(NowTodayText.wh(t)?.out, "10")
    }

    func testADayRowWithNoWattsIsADashNotZero() {
        let rows = stride(from: day0 + 60, to: day0 + 660, by: 60).map {
            ChargePoint(ts: $0, soc: nil, watts: nil, onAC: true, state: "ac", limit: nil)
        }
        let d = HistoryMetrics.dayRows(raw: rows, agg: [:], now: day0 + 700, calendar: utc, days: 1)
        let row = try! XCTUnwrap(d.last)
        XCTAssertFalse(row.whMeasured)
        XCTAssertEqual(DayPageModel.whColumns(row).first, "—")
        XCTAssertEqual(DayPageModel.whColumns(row).second, "—")
        XCTAssertEqual(DayPageModel.awakeText(row), "0h", "the record covers the time; on battery it was 0")
        XCTAssertEqual(DayPageModel.awakeText(row, noBattery: true), "—")
        XCTAssertTrue(DayPageModel.rowAXValue(row).hasPrefix("no energy measured"))
    }

    func testADayWhoseRecordCoversNoAwakeTimeIsADash() {
        // One lone row: the day has a record but no held stretch, so nothing awake was measured.
        let lone = [ChargePoint(ts: day0 + 60, soc: 50, watts: -10, onAC: false, state: "discharging", limit: 80)]
        XCTAssertTrue(HistoryMetrics.dayRows(raw: [], agg: [:], now: day0 + 700, calendar: utc, days: 1).isEmpty,
                      "a day with no rows at all is not listed")
        let d = HistoryMetrics.dayRows(raw: lone, agg: [:], now: day0 + 700, calendar: utc, days: 1)
        let row = try! XCTUnwrap(d.last)
        XCTAssertFalse(row.awakeRecorded)
        XCTAssertEqual(DayPageModel.awakeText(row), "—")
        XCTAssertEqual(DayPageModel.whColumns(row).first, "—")
    }

    // MARK: F5 — adapter plain words; GPU "not available"

    func testAdapterFailureShowsPlainWords() {
        let failed = EnergyPageModel.adapterRow(state: .unavailable("no AppleSmartBattery service matched"), last: nil)
        XCTAssertEqual(failed.value, "—")
        XCTAssertEqual(failed.faint, "· Couldn't read the power adapter.")
    }

    func testGPUIsNotAvailableAfterAWindowWithNoValue() {
        XCTAssertEqual(EnergyPageModel.railRows([], hasProbed: false, hasAttempted: false).first?.faint, "· measuring…")
        XCTAssertEqual(EnergyPageModel.railRows([], hasProbed: false, hasAttempted: true).first?.faint,
                       EnergyPageModel.railNotAvailable)
        XCTAssertEqual(EnergyPageModel.railRows([], hasProbed: true, hasAttempted: true).first?.faint, "· no live rail")
    }

    func testComponentReaderMarksAnAttemptThatReturnedNothing() async {
        struct Empty: ComponentPowerSampling {
            func sampleEnergyDeltas(intervalSeconds: Double) -> [RawRailDelta]? { nil }
        }
        let reader = ComponentPowerReader(sampler: Empty())
        XCTAssertFalse(reader.hasAttempted)
        await reader.refresh()
        XCTAssertTrue(reader.hasAttempted)
        XCTAssertFalse(reader.hasProbed)
    }

    // MARK: F8 — the Settings helper note follows the registration

    func testNoHelperProcessLineFollowsTheRegistration() {
        let image = HelperDaemonImage(daemonStartedAt: nil, bundledBuiltAt: Date(timeIntervalSince1970: 0))
        let fmt: (Date) -> String = { _ in "x" }
        XCTAssertEqual(HelperHealthCopy.daemonDetail(image, registration: .enabled, formatted: fmt),
                       "No helper process is running right now — macOS starts it on the next request.")
        for state in [HelperUIState.requiresApproval, .untrustedLocation, .signatureMismatch, .needsManualReset,
                      .notRegistered, .notFound] {
            let line = HelperHealthCopy.daemonDetail(image, registration: state, formatted: fmt) ?? ""
            XCTAssertFalse(line.contains("starts it on the next request"),
                           "\(state): an unapproved or untrusted helper is never started on request")
        }
        XCTAssertTrue((HelperHealthCopy.daemonDetail(image, registration: .untrustedLocation, formatted: fmt) ?? "")
            .contains("Open Battery from Applications"))
    }

    // MARK: F6 — every banner sentence fits two lines at the banner's real width

    /// The banner's text column at the popover's real width: the 298 pt page, less the banner's 12 pt padding
    /// each side, the 17 pt symbol, two 8 pt gaps and the 15 pt chevron (≈ 6.4 pt wide, semibold ≈ 6.9).
    static let bannerTextWidth: CGFloat = 298 - 24 - 17 - 8 - 8 - 7

    private func lineCount(_ text: String, width: CGFloat) -> Int {
        let storage = NSTextStorage(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var n = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, _, _ in n += 1 }
        return n
    }

    func testEveryHelperBannerSentenceFitsTwoLines() {
        var sentences = [HelperUIState.requiresApproval, .signatureMismatch, .untrustedLocation, .needsManualReset,
                         .notRegistered, .notFound].map(\.bannerText)
        sentences += [HelperHealthVerdict.unreachable, .unreachableStale, .stale].map(HelperHealthCopy.bannerText(for:))
        for s in sentences {
            XCTAssertLessThanOrEqual(lineCount(s, width: Self.bannerTextWidth), 2, "\"\(s)\" runs past two lines")
        }
    }

    func testEveryChargeProblemBannerFitsTwoLines() {
        let sources = ["", "Scheduled: ", "Top Up: ", "Shortcut: "]
        let causes: [ErrorCause] = [.shortcutsBinaryAbsent, .nonzeroExit(code: 255), .launchFailed, .getOutputUnparseable,
                                    .limitMismatchAfterSet, .telemetryReadFailure, .automationBlocked]
        var sentences = causes.flatMap { c in sources.map { $0 + ChargeStatusStrings.errorLabel(c) } }
        sentences += [ChargeStatusStrings.resumeRestorePointLostNote, BehaviorConfirm.flowOnlyNote,
                      ChargeStatusStrings.limitReadProblemLabel(.missingShortcut)]
        for s in sentences.map(BannerTwoLine.form) {
            XCTAssertLessThanOrEqual(lineCount(s, width: Self.bannerTextWidth), 2, "\"\(s)\" runs past two lines")
        }
    }

    /// The Top Up pill's text room on the Now page: the render harness's `now · now-topup` cut
    /// "Topping up · 32% → 100%, then 80%" at "…then 8…", which measures 196.5 pt (2026-12-25). Kept 4 pt under it.
    static let topUpPillTextWidth: CGFloat = 192

    func testEveryTopUpProgressLineFitsThePill() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        var lines: [String] = []
        for soc in [nil, 1, 9, 10, 88, 99] as [Int?] {
            for limit in [nil, 50, 80, 95, 100] as [Int?] {
                lines.append(PopoverDetailStrings.topUpProgress(soc: soc, restoringTo: limit))
            }
        }
        for line in lines {
            let width = (line as NSString).size(withAttributes: [.font: font]).width
            XCTAssertLessThanOrEqual(width, Self.topUpPillTextWidth, "\"\(line)\" is cut off in the Top Up pill (\(width) pt)")
        }
    }

    func testTheUntrustedCopyBannerIsShortButHoversInFull() {
        XCTAssertNotEqual(HelperUIState.untrustedLocation.bannerText, HelperUIState.untrustedLocation.guidance)
        XCTAssertTrue(HelperUIState.untrustedLocation.bannerText.contains("Applications"))
        var inputs = PopoverBannerInputs()
        inputs.chargeProblem = true
        inputs.chargeProblemMessage = ChargeStatusStrings.errorLabel(.automationBlocked)
        let banner = PopoverBannerMapper.banner(for: inputs)
        XCTAssertNotEqual(banner?.message, inputs.chargeProblemMessage, "the banner shows the short form")
        XCTAssertEqual(banner?.hoverText, inputs.chargeProblemMessage, "the hover carries the sentence in full")
    }

    // MARK: F7 — the Automation hint is one sentence with an in-page link

    func testEveningHoldHintLinkStaysInThePage() {
        XCTAssertEqual(AutomationPageModel.eveningHoldURL.scheme, "battery-internal")
        XCTAssertEqual(AutomationPageModel.eveningHoldLink, "22:00 → 80%")
    }

    // MARK: F11 — no pref is written after the prefs are removed

    func testNoSuggestionPrefIsWrittenAfterThePrefsAreRemoved() {
        final class Svc: LoginItemServicing {
            var status: LoginStatus = .notRegistered
            func register() throws {}
            func unregister() throws {}
        }
        let suite = "waveE.prefs.\(UUID().uuidString)"
        let defaults = GatedUserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LoginItemModel(service: Svc(), defaults: defaults)
        XCTAssertFalse(model.suggestionShown)
        defaults.closeWrites()
        XCTAssertTrue(model.suggestionShown, "the Settings onAppear must not want to mark it again")
        model.markSuggestionShown()
        XCTAssertNil(defaults.object(forKey: "loginItem.suggestionShown.v1"), "nothing is written after removal")
    }

    func testTheSuggestionIsStillMarkedBeforeRemoval() {
        final class Svc: LoginItemServicing {
            var status: LoginStatus = .notRegistered
            func register() throws {}
            func unregister() throws {}
        }
        let suite = "waveE.prefs.\(UUID().uuidString)"
        let defaults = GatedUserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = LoginItemModel(service: Svc(), defaults: defaults)
        model.markSuggestionShown()
        XCTAssertTrue(model.suggestionShown)
    }
}
