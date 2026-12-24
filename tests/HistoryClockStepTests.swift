import XCTest

/// Retention follows a persisted day ratchet bounded by monotonic time: a clock set forward or back
/// cannot by itself delete history.
@MainActor
final class HistoryClockStepTests: XCTestCase {

    var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("histclock-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        clock = day0
        mono.seconds = 1_000
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // a UTC midnight (multiple of 86400) as the test epoch base
    let day0 = 1_749_600_000
    let d = 86_400

    private final class MonoBox { var seconds: Int? = 1_000 }
    private let mono = MonoBox()
    private var clock = 0

    private func store() -> HistoryStore {
        HistoryStore(root: dir, now: { [unowned self] in clock }, monotonic: { [mono] in mono.seconds })
    }
    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    private func rawExists(_ ts: Int) -> Bool { exists("charge-\(HistoryFormat.dayKey(ts)).jsonl") }
    private func aggExists(_ ts: Int) -> Bool { exists("agg-\(HistoryFormat.monthKey(ts)).json") }
    private func writeAgg(_ ts: Int) throws {
        let a = HourlyAggregate(socMin: 40, socMax: 60, socAvg: 55, wattsAvg: 5, acFraction: 1,
                                dominantState: "charging", count: 1)
        try JSONEncoder().encode([String(ts): a]).write(to: url("agg-\(HistoryFormat.monthKey(ts)).json"))
    }
    private func writeRaw(_ ts: Int) throws {
        let row = ChargePoint(ts: ts + 10, soc: 80, watts: 10, onAC: true, state: "charging", limit: 80)
        let line = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        try (line + "\n").write(to: url("charge-\(HistoryFormat.dayKey(ts)).jsonl"), atomically: true,
                                encoding: .utf8)
    }
    private func writeHealth(_ stamps: [Int]) throws {
        let lines = try stamps.map {
            String(decoding: try JSONEncoder().encode(HealthPoint(ts: $0, healthPct: 98, cycles: 10,
                                                                  maxCap_mAh: 5000)), as: UTF8.self)
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url("health.jsonl"), atomically: true,
                                                         encoding: .utf8)
    }
    private func healthLineCount() -> Int {
        ((try? String(contentsOf: url("health.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }
    private func setAside() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".maintained.unreadable.") }
    }
    private func sample(soc: Int) -> HistorySample {
        HistorySample(soc: soc, watts: 10, onAC: true, state: "charging", limit: 80,
                      healthPct: nil, cycles: nil, maxCap_mAh: nil)
    }
    private func through(_ s: HistoryStore) -> Int? {
        if case .marker(let m) = s.maintenanceMarkerRead() { return m.through }
        return nil
    }

    func testRatchetAdvanceRules() {
        typealias S = HistoryStore
        let T = day0
        let m = MaintenanceMarker(through: T, mono: 1_000)
        XCTAssertEqual(S.advancedThrough(m, now: T + 400*d, monoNow: 1_060), T + 60)              // jump ahead
        XCTAssertEqual(S.advancedThrough(m, now: T + 30*d, monoNow: 1_000 + 30*d), T + 30*d)     // real time
        XCTAssertEqual(S.advancedThrough(m, now: T + 30*d, monoNow: 10), T + 2*d)                // reboot
        XCTAssertEqual(S.advancedThrough(m, now: T + d, monoNow: 10), T + d)                     // never past now
        XCTAssertEqual(S.advancedThrough(m, now: T + 30*d, monoNow: nil), T)                     // unread
        XCTAssertEqual(S.advancedThrough(m, now: T - 30*d, monoNow: 1_060), T)                   // set back
        let noMono = MaintenanceMarker(through: T, mono: nil)
        XCTAssertEqual(S.advancedThrough(noMono, now: T + 30*d, monoNow: 30*d), T)
    }

    func testRelaunchesWithTheClockAheadDoNotAdvanceRetention() throws {
        store().runMaintenance()                            // empty store: ratchet at day0
        try writeAgg(day0 - 62*d)
        try writeRaw(day0 - 7*d)                            // one day inside raw retention
        try writeHealth([day0 - 60*d, day0 - d])
        clock = day0 + 365*d
        for run in 1...30 {
            mono.seconds = 1_000 + run*60
            store().runMaintenance()                        // a new store each time: a relaunch
        }
        XCTAssertTrue(rawExists(day0 - 7*d))
        XCTAssertTrue(aggExists(day0 - 62*d))
        XCTAssertEqual(healthLineCount(), 2)
        XCTAssertEqual(through(store()), day0 + 30*60)
    }

    func testAMarkerHoldingIntMaxCannotCrash() throws {
        try "{\"through\":\(Int.max),\"mono\":1}".write(to: url(".maintained"), atomically: true, encoding: .utf8)
        try writeRaw(day0 - 10*d)
        let s = store()
        XCTAssertEqual(s.maintenanceMarkerRead(), .unreadable)
        s.refreshUnreadableHistory()
        s.runMaintenance()
        XCTAssertTrue(rawExists(day0 - 10*d))
        XCTAssertEqual(try setAside().count, 1)
    }

    func testAnUnreadMonotonicClockKeepsTheBaseline() throws {
        let s = store()
        s.runMaintenance()
        clock = day0 + 3*d
        mono.seconds = nil
        s.runMaintenance()
        XCTAssertEqual(s.maintenanceMarkerRead(), .marker(MaintenanceMarker(through: day0, mono: 1_000)))
        mono.seconds = 1_000 + 3*d
        s.runMaintenance()
        XCTAssertEqual(through(s), day0 + 3*d)
    }

    func testTheMarkerReadIsThreeState() throws {
        let s = store()
        XCTAssertEqual(s.maintenanceMarkerRead(), .missing)
        try "{\"through\":\(day0)}".write(to: url(".maintained"), atomically: true, encoding: .utf8)
        XCTAssertEqual(s.maintenanceMarkerRead(), .marker(MaintenanceMarker(through: day0, mono: nil)))
        try "{\"mono\":5}".write(to: url(".maintained"), atomically: true, encoding: .utf8)
        XCTAssertEqual(s.maintenanceMarkerRead(), .unreadable)
    }

    func testTheContinuousClockReads() {
        XCTAssertNotNil(HistoryStore.continuousSeconds())
    }

    func testAClockThirteenMonthsAheadDeletesNoMonthAndNoHealthRow() throws {
        try writeAgg(day0 - 62*d)
        try writeHealth([day0 - 60*d, day0 - d])
        let s = store()
        s.runMaintenance()
        XCTAssertEqual(through(s), day0)

        clock = day0 + 400*d
        mono.seconds = 1_060
        s.runMaintenance()

        XCTAssertTrue(aggExists(day0 - 62*d))
        XCTAssertEqual(healthLineCount(), 2)
        XCTAssertEqual(s.maintenanceMarkerRead(), .marker(MaintenanceMarker(through: day0 + 60, mono: 1_060)))
    }

    func testAClockAheadAtFirstRunCannotKeepPruning() throws {
        clock = day0 + 400*d
        let s = store()
        s.runMaintenance()                                  // no marker: trusts the clock
        XCTAssertEqual(through(s), day0 + 400*d)

        try writeAgg(day0 - 62*d)
        try writeRaw(day0 - 6*d)
        try writeHealth([day0 - 60*d, day0 - d])
        clock = day0
        mono.seconds = 1_060
        s.runMaintenance()
        XCTAssertTrue(aggExists(day0 - 62*d))
        XCTAssertTrue(rawExists(day0 - 6*d))
        XCTAssertEqual(healthLineCount(), 2)

        for day in 1...3 {
            clock = day0 + day*d
            mono.seconds = 1_060 + day*d
            s.runMaintenance()
            XCTAssertTrue(aggExists(day0 - 62*d), "run on day \(day)")
            XCTAssertEqual(healthLineCount(), 2, "run on day \(day)")
        }
        XCTAssertEqual(through(s), day0 + 400*d, "the ratchet itself never moves backward")
        XCTAssertFalse(rawExists(day0 - 6*d), "normal retention follows the corrected clock")
    }

    func testAClockSetBackMovesNothingBackwardAndDeletesNothingNew() throws {
        let s = store()
        s.runMaintenance()
        try writeRaw(day0 - 6*d)
        clock = day0 - 30*d
        mono.seconds = 1_060
        s.runMaintenance()
        XCTAssertTrue(rawExists(day0 - 6*d))
        XCTAssertEqual(through(s), day0)
    }

    func testRealElapsedTimeIncludingSleepAdvancesRetentionFully() throws {
        mono.seconds = 0
        let s = store()
        s.runMaintenance()
        try writeRaw(day0 + d)
        clock = day0 + 30*d
        mono.seconds = 30*d                                 // slept through it
        s.runMaintenance()
        XCTAssertFalse(rawExists(day0 + d))
        XCTAssertTrue(aggExists(day0 + d), "folded before it was deleted")
        XCTAssertEqual(through(s), day0 + 30*d)
    }

    func testAcrossARebootRetentionAdvancesAtMostTwoDaysPerRun() throws {
        mono.seconds = 900_000
        let s = store()
        s.runMaintenance()
        try writeRaw(day0 - 6*d)
        try writeRaw(day0 - 4*d)
        clock = day0 + 30*d
        mono.seconds = 50
        s.runMaintenance()
        XCTAssertEqual(through(s), day0 + 2*d)
        XCTAssertFalse(rawExists(day0 - 6*d))
        XCTAssertTrue(aggExists(day0 - 6*d))
        XCTAssertTrue(rawExists(day0 - 4*d))
    }

    func testAnUnreadableMarkerDeletesNothingAndIsSetAside() throws {
        try "{".write(to: url(".maintained"), atomically: true, encoding: .utf8)
        let old = day0 - 10*d
        let ancient = day0 - 15*31*d
        try writeRaw(old)
        try writeAgg(ancient)
        try writeHealth([ancient, day0 - d])
        let s = store()
        s.runMaintenance()

        XCTAssertTrue(rawExists(old))
        XCTAssertTrue(aggExists(old), "the folds still run")
        XCTAssertTrue(aggExists(ancient))
        XCTAssertEqual(healthLineCount(), 2)
        XCTAssertFalse(exists(".maintained"), "nothing new is written that run")
        let aside = try setAside()
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try? String(contentsOf: url(aside.first ?? ""), encoding: .utf8), "{")

        s.runMaintenance()                                  // missing marker: normal retention
        XCTAssertFalse(rawExists(old))
        XCTAssertFalse(aggExists(ancient))
        XCTAssertEqual(healthLineCount(), 1)
    }

    func testTheHealthPageRefreshNeverWritesTheMarker() throws {
        let s = store()
        s.refreshUnreadableHistory()
        XCTAssertFalse(exists(".maintained"))
        try "{".write(to: url(".maintained"), atomically: true, encoding: .utf8)
        s.refreshUnreadableHistory()
        XCTAssertEqual(try String(contentsOf: url(".maintained"), encoding: .utf8), "{")
        XCTAssertEqual(try setAside(), [])
    }

    func testRowsDatedIntoACompactedDayDoNotRecreateItOrOverwriteItsHours() throws {
        let old = day0 - 10*d
        let hour = old + 3600
        try writeRaw(hour)
        let s = store()
        s.runMaintenance()
        let before = s.readAggregate(HistoryFormat.monthKey(old))[String(hour)]
        XCTAssertNotNil(before)
        XCTAssertFalse(rawExists(old))

        clock = hour + 120                                  // set back into that compacted hour
        s.ingest(sample(soc: 99))
        s.flush()
        XCTAssertFalse(rawExists(old), "a compacted day is not re-created")
        XCTAssertFalse(s.rawWriteFailed, "a row left out on purpose is not a failed write")

        clock = day0 + 100
        s.ingest(sample(soc: 70))
        s.flush()
        s.runMaintenance()
        XCTAssertEqual(s.readAggregate(HistoryFormat.monthKey(old))[String(hour)], before)
        XCTAssertTrue(rawExists(day0), "recording resumes once the clock is right")
    }

    func testRowsForAnOldDayWithNoAggregateStillLand() {
        clock = day0 - 20*d
        let s = store()
        s.ingest(sample(soc: 60))
        s.flush()
        XCTAssertTrue(rawExists(day0 - 20*d))
    }

    func testRowsStillLandWhenTheMonthWillNotRead() throws {
        clock = day0 - 20*d
        try "{".write(to: url("agg-\(HistoryFormat.monthKey(clock)).json"), atomically: true, encoding: .utf8)
        let s = store()
        s.ingest(sample(soc: 60))
        s.flush()
        XCTAssertTrue(rawExists(day0 - 20*d), "an unread month is not proof the day was compacted")
    }
}
