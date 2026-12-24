import XCTest
import IOKit.ps
@testable import Battery

/// Spec 33 §1: what the watcher reads on a monitor tick, and what it reports. No hardware: a scripted
/// accessory reader and a scripted Razer transport. The off-main Razer read is awaited through
/// `razerRead`, never slept on.
@MainActor
final class DeviceWatcherTests: XCTestCase {

    private final class FakeAccessories: AccessoryPowerSourceReading, @unchecked Sendable {
        // Set before the tick and read on the main actor only.
        var outcome: AccessoryReadOutcome
        init(_ outcome: AccessoryReadOutcome) { self.outcome = outcome }
        func read() -> AccessoryReadOutcome { outcome }
    }

    /// Records which thread the blocking exchange ran on.
    private final class ThreadRecordingTransport: RazerHIDTransport, @unchecked Sendable {
        let base: FakeRazerHIDTransport
        private let lock = NSLock()      // guards `_mainThreadExchanges`
        private var _mainThreadExchanges = 0
        var mainThreadExchanges: Int { lock.withLock { _mainThreadExchanges } }
        init(_ base: FakeRazerHIDTransport) { self.base = base }
        func access() -> RazerAccess { base.access() }
        func isPresent(_ model: RazerModel) -> Bool { base.isPresent(model) }
        func exchange(_ request: [UInt8], model: RazerModel) -> [UInt8]? {
            if Thread.isMainThread { lock.withLock { _mainThreadExchanges += 1 } }
            return base.exchange(request, model: model)
        }
    }

    private final class Clock { var t = Date(timeIntervalSinceReferenceDate: 0) }

    private final class Reports {
        var all: [(readings: [DeviceAlertReading], source: DeviceAlertSource)] = []
    }

    private func makeWatcher(accessories: AccessoryReadOutcome = .unavailable("test"),
                             transport: (any RazerHIDTransport)? = nil,
                             razerEnabled: Bool = true,
                             clock: Clock = Clock()) -> (DeviceWatcher, Reports) {
        let watcher = DeviceWatcher(accessories: FakeAccessories(accessories),
                                    razer: transport.map { RazerBatteryReader(transport: $0) },
                                    razerEnabled: { razerEnabled },
                                    notificationsEnabled: { true },
                                    now: { clock.t })
        let reports = Reports()
        watcher.onReadings = { reports.all.append(($0, $1)) }
        return (watcher, reports)
    }

    private func answeringMouse(level: UInt8 = 128) -> FakeRazerHIDTransport {
        FakeRazerHIDTransport(replies: [
            0x80: FakeRazerHIDTransport.reply(commandID: 0x80, value: level),
            0x84: FakeRazerHIDTransport.reply(commandID: 0x84, value: 0),
        ])
    }

    // MARK: accessories

    func testReadFailureReportsNothing() {
        let (watcher, reports) = makeWatcher(accessories: .unavailable("no snapshot"))
        watcher.tick()
        XCTAssertTrue(reports.all.isEmpty)
    }

    func testSuccessfulReadReportsAccessoryReadings() {
        let airpods = AccessoryPowerSource(name: "AirPods Max", accessoryID: "A", partID: "Single",
                                           category: "Headset", percent: 19, isCharging: false,
                                           transport: "Bluetooth")
        let (watcher, reports) = makeWatcher(accessories: .read([airpods]))
        watcher.tick()
        XCTAssertEqual(reports.all.count, 1)
        XCTAssertEqual(reports.all.first?.source, .accessories)
        XCTAssertEqual(reports.all.first?.readings.map(\.percent), [19])
        XCTAssertEqual(reports.all.first?.readings.map(\.name), ["AirPods Max"])
    }

    /// An empty SUCCESSFUL read is the rules' silent seeding, so it must reach them.
    func testSuccessfulEmptyReadIsReported() {
        let (watcher, reports) = makeWatcher(accessories: .read([]))
        watcher.tick()
        XCTAssertEqual(reports.all.count, 1)
        XCTAssertEqual(reports.all.first?.readings, [])
    }

    // MARK: Razer

    func testRazerSkippedWhenDisabled() async {
        let mouse = answeringMouse()
        let clock = Clock()
        let (watcher, reports) = makeWatcher(transport: mouse, razerEnabled: false, clock: clock)
        for t in [0.0, 300, 600] {
            clock.t = Date(timeIntervalSinceReferenceDate: t)
            watcher.tick()
            await watcher.razerRead?.value
        }
        XCTAssertEqual(mouse.exchangeCount, 0)
        XCTAssertEqual(reports.all.map(\.source), [.razer], "the one deliberate empty seed, on the first tick")
        XCTAssertEqual(reports.all.first?.readings, [])
    }

    func testMasterOffMeansNoRazerRead() async {
        let mouse = answeringMouse()
        let clock = Clock()
        let watcher = DeviceWatcher(accessories: FakeAccessories(.unavailable("test")),
                                    razer: RazerBatteryReader(transport: mouse),
                                    razerEnabled: { true }, notificationsEnabled: { false }, now: { clock.t })
        for t in [0.0, 300, 600] {
            clock.t = Date(timeIntervalSinceReferenceDate: t)
            watcher.tick()
            await watcher.razerRead?.value
        }
        XCTAssertEqual(mouse.exchangeCount, 0)
    }

    // MARK: Razer seeding, through the rules

    /// Ticks a watcher at each switch position (one Razer interval apart) with a mouse at 15 %, and
    /// returns the events the rules gave for each tick.
    private func razerEvents(switchPerTick: [Bool]) async -> [[DeviceAlertEvent]] {
        let clock = Clock()
        var enabled = false
        var rules = DeviceAlertRules()
        var events: [DeviceAlertEvent] = []
        let watcher = DeviceWatcher(accessories: FakeAccessories(.unavailable("test")),
                                    razer: RazerBatteryReader(transport: answeringMouse(level: 38)),
                                    razerEnabled: { enabled }, notificationsEnabled: { true },
                                    now: { clock.t })
        watcher.onReadings = {
            events += rules.observe($0, from: $1, settings: DeviceAlertSettings(
                lowEnabled: true, chargingEnabled: true, lowThreshold: nil))
        }
        var perTick: [[DeviceAlertEvent]] = []
        for (i, on) in switchPerTick.enumerated() {
            enabled = on
            clock.t = Date(timeIntervalSinceReferenceDate: Double(i) * 300)
            events = []
            watcher.tick()
            await watcher.razerRead?.value
            perTick.append(events)
        }
        return perTick
    }

    func testRazerTurnedOnMidRunWithLowMouseNotifiesOnce() async {
        let ticks = await razerEvents(switchPerTick: [false, true, true])
        XCTAssertEqual(ticks.map(\.count), [0, 1, 0])
        guard case .low(let reading)? = ticks[1].first else { return XCTFail("expected .low, got \(ticks[1])") }
        XCTAssertEqual(reading.percent, 15)
    }

    func testRazerOnAtLaunchSeedsSilently() async {
        let ticks = await razerEvents(switchPerTick: [true, true])
        XCTAssertEqual(ticks, [[], []])
    }

    /// Holds every exchange until `release()`, so a read can be kept in flight.
    private final class HangingTransport: RazerHIDTransport, @unchecked Sendable {
        let base: FakeRazerHIDTransport
        private let gate = DispatchSemaphore(value: 0)
        init(_ base: FakeRazerHIDTransport) { self.base = base }
        func release() { gate.signal(); gate.signal() }      // one read is two exchanges
        func access() -> RazerAccess { base.access() }
        func isPresent(_ model: RazerModel) -> Bool { base.isPresent(model) }
        func exchange(_ request: [UInt8], model: RazerModel) -> [UInt8]? {
            gate.wait()
            return base.exchange(request, model: model)
        }
    }

    func testHungRazerReadIsLoggedOnceAndNotRestarted() async {
        let transport = HangingTransport(answeringMouse())
        let clock = Clock()
        var stuck: [Int] = []
        let watcher = DeviceWatcher(accessories: FakeAccessories(.unavailable("test")),
                                    razer: RazerBatteryReader(transport: transport),
                                    razerEnabled: { true }, notificationsEnabled: { true },
                                    now: { clock.t }, logStuck: { stuck.append($0) })
        watcher.tick()
        let first = watcher.razerRead
        for t in [30.0, 31, 91, 600] {
            clock.t = Date(timeIntervalSinceReferenceDate: t)
            watcher.tick()
        }
        XCTAssertEqual(stuck, [31])
        transport.release()
        await first?.value
        await watcher.razerRead?.value
        XCTAssertEqual(transport.base.exchangeCount, 2, "no second read was started")
    }

    func testRazerAtMostEveryInterval() async {
        let mouse = answeringMouse()
        let clock = Clock()
        let (watcher, reports) = makeWatcher(transport: mouse, clock: clock)
        var counts: [Int] = []
        for t in [0.0, 60, 299, 300] {
            clock.t = Date(timeIntervalSinceReferenceDate: t)
            watcher.tick()
            await watcher.razerRead?.value
            counts.append(mouse.exchangeCount)
        }
        XCTAssertEqual(counts, [2, 2, 2, 4], "one read is two exchanges: battery, then charging")
        XCTAssertEqual(reports.all.map(\.source), [.razer, .razer])
        XCTAssertEqual(reports.all.first?.readings.map(\.percent), [50])
        XCTAssertEqual(reports.all.first?.readings.first?.charging, false)
    }

    func testRazerNeverStartsASecondReadWhileOneIsInFlight() async {
        let mouse = answeringMouse()
        let clock = Clock()
        let (watcher, reports) = makeWatcher(transport: mouse, clock: clock)
        watcher.tick()
        let first = watcher.razerRead
        // No await between the ticks: the first read cannot have been delivered to the main actor yet.
        clock.t = Date(timeIntervalSinceReferenceDate: 600)
        watcher.tick()
        await first?.value
        await watcher.razerRead?.value
        XCTAssertEqual(mouse.exchangeCount, 2)
        XCTAssertEqual(reports.all.count, 1)
    }

    func testRazerReadFinishingAfterSwitchOffReportsNothing() async {
        let mouse = answeringMouse()
        let clock = Clock()
        var enabled = true
        let watcher = DeviceWatcher(accessories: FakeAccessories(.unavailable("test")),
                                    razer: RazerBatteryReader(transport: mouse),
                                    razerEnabled: { enabled }, notificationsEnabled: { true },
                                    now: { clock.t })
        var reports = 0
        watcher.onReadings = { _, _ in reports += 1 }
        watcher.tick()
        // No await since the tick: the read cannot have been delivered to the main actor yet.
        enabled = false
        await watcher.razerRead?.value
        XCTAssertEqual(mouse.exchangeCount, 2)
        XCTAssertEqual(reports, 0)

        enabled = true
        clock.t = Date(timeIntervalSinceReferenceDate: 300)
        watcher.tick()
        await watcher.razerRead?.value
        XCTAssertEqual(mouse.exchangeCount, 4, "the dropped read must still clear the in-flight flag")
        XCTAssertEqual(reports, 1)
    }

    func testRazerReadRunsOffTheMainThread() async {
        let transport = ThreadRecordingTransport(answeringMouse())
        let (watcher, _) = makeWatcher(transport: transport)
        watcher.tick()
        await watcher.razerRead?.value
        XCTAssertEqual(transport.base.exchangeCount, 2)
        XCTAssertEqual(transport.mainThreadExchanges, 0)
    }

    func testRazerUnreadReportsNothing() async {
        let silent = FakeRazerHIDTransport()                       // granted, present, no reply
        let denied = FakeRazerHIDTransport(access: .denied)
        let absent = FakeRazerHIDTransport(present: false)
        for transport in [silent, denied, absent] {
            let (watcher, reports) = makeWatcher(transport: transport)
            watcher.tick()
            XCTAssertNotNil(watcher.razerRead)
            await watcher.razerRead?.value
            XCTAssertTrue(reports.all.isEmpty)
        }
    }

    // MARK: the log line the live check reads

    func testLogLineNamesTheOutcomeAndReason() {
        XCTAssertEqual(DeviceWatcher.logLine(.reading(percent: 50, charging: true)), "reading: 50%, charging")
        XCTAssertEqual(DeviceWatcher.logLine(.reading(percent: 50, charging: false)), "reading: 50%, not charging")
        XCTAssertEqual(DeviceWatcher.logLine(.reading(percent: 50, charging: nil)), "reading: 50%, charging unread")
        XCTAssertEqual(DeviceWatcher.logLine(.absent), "absent")
        XCTAssertEqual(DeviceWatcher.logLine(.unread("busy")), "unread: busy")
    }

    func testUnreadReasonsTellPermissionFromProtocol() {
        func outcome(_ transport: FakeRazerHIDTransport) -> String {
            DeviceWatcher.logLine(RazerBatteryReader(transport: transport).read())
        }
        func replying(_ reply: [UInt8]) -> FakeRazerHIDTransport { FakeRazerHIDTransport(replies: [0x80: reply]) }
        XCTAssertEqual(outcome(FakeRazerHIDTransport(access: .denied)), "unread: not granted")
        XCTAssertEqual(outcome(FakeRazerHIDTransport()), "unread: no reply")
        XCTAssertEqual(outcome(replying(FakeRazerHIDTransport.reply(commandID: 0x80, value: 9, status: 0x01))),
                       "unread: busy")
        XCTAssertEqual(outcome(replying(FakeRazerHIDTransport.reply(commandID: 0x80, value: 9, status: 0x03))),
                       "unread: failed status 0x03")
        XCTAssertEqual(outcome(replying(FakeRazerHIDTransport.reply(commandID: 0x80, value: 9, transactionID: 0x3f))),
                       "unread: mismatched")
        XCTAssertEqual(outcome(replying([0x02])), "unread: malformed")
        XCTAssertEqual(outcome(replying(FakeRazerHIDTransport.reply(commandID: 0x80, value: 0))),
                       "unread: no level (asleep or off)")
    }

    // MARK: the monitor tick

    func testMonitorTicksOnPollAndPowerSourceEventOnly() {
        let reader = MockPowerSourceReader(live: [kIOPSCurrentCapacityKey: 50])
        let repeating = EventTelemetryTests.MockRepeating()
        var time: TimeInterval = 1000
        let monitor = BatteryMonitor(reader: reader, repeatingScheduler: repeating,
                                     oneShot: EventTelemetryTests.MockOneShot(), monotonicNow: { time })
        var ticks = 0
        monitor.onTick = { ticks += 1 }
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(ticks, 0)
        repeating.fireTick()
        XCTAssertEqual(ticks, 1)
        time += 10
        reader.fireChange()
        XCTAssertEqual(ticks, 2)
        time += 0.1
        reader.fireChange()
        XCTAssertEqual(ticks, 2, "a debounced event is not a tick")
    }
    /// QA round 1, T4: a clock set back by hours does not hold the next Razer read for those hours.
    func testRazerReadsAgainAfterTheClockGoesBack() async {
        let mouse = answeringMouse()
        let clock = Clock()
        let (watcher, _) = makeWatcher(transport: mouse, clock: clock)
        clock.t = Date(timeIntervalSinceReferenceDate: 10_000)
        watcher.tick()
        await watcher.razerRead?.value
        XCTAssertEqual(mouse.exchangeCount, 2)
        clock.t = Date(timeIntervalSinceReferenceDate: 0)   // back 10 000 s
        watcher.tick()
        await watcher.razerRead?.value
        XCTAssertEqual(mouse.exchangeCount, 4, "the interval is a gap either way")
    }
}
