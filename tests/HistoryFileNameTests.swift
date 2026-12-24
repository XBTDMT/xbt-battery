import XCTest

/// Only exact `agg-YYYY-MM.json` / `charge-YYYY-MM-DD.jsonl` names are the store's files. A copy or a
/// rename is left alone: never folded, pruned, shown or named.
@MainActor
final class HistoryFileNameTests: XCTestCase {

    var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("histname-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir); super.tearDown() }

    // a UTC midnight (multiple of 86400) as the test epoch base
    let day0 = 1_749_600_000

    private func store() -> HistoryStore { let t = day0; return HistoryStore(root: dir, now: { t }) }
    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
    private func writeAgg(_ name: String, hour: Int, socAvg: Double) throws {
        let a = HourlyAggregate(socMin: 40, socMax: 60, socAvg: socAvg, wattsAvg: 5, acFraction: 1,
                                dominantState: "charging", count: 1)
        try JSONEncoder().encode([String(hour): a]).write(to: url(name))
    }
    private func cp(_ ts: Int) -> ChargePoint {
        ChargePoint(ts: ts, soc: 80, watts: 10, onAC: true, state: "charging", limit: 80)
    }
    private func writeRaw(_ name: String, _ rows: [ChargePoint], tail: String = "") throws {
        let lines = try rows.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n" + tail).write(to: url(name), atomically: true, encoding: .utf8)
    }

    func testStrictDayKeys() {
        XCTAssertEqual(HistoryFormat.dayStart(ofDayKey: "2026-09-14"), 1_789_344_000)
        for bad in ["2026-09-14 copy", "2026-09-14 2", "2026-09-14.bad", "2026-9-14", "2026-02-30", "", "1970-01-01x"] {
            XCTAssertNil(HistoryFormat.dayStart(ofDayKey: bad), bad)
        }
    }

    func testStrictMonthKeys() {
        XCTAssertEqual(HistoryFormat.monthEnd(ofMonthKey: "2026-09"), 1_790_812_799)   // 2026-10-01T00:00Z − 1
        for bad in ["2026-09 copy", "2026-09 2", "2026-09.bad", "2026-09-old", "2026-13", "2026-9", ""] {
            XCTAssertNil(HistoryFormat.monthEnd(ofMonthKey: bad), bad)
        }
    }

    func testAggregatingAKeyThatIsNotADayReportsNothingDurable() {
        XCTAssertFalse(store().aggregate(day: "2026-09-14 copy"))
    }

    func testCopiedAndRenamedMonthFilesSurviveMaintenance() throws {
        let recent = day0 - 62 * 86400
        let ancient = day0 - 15 * 31 * 86400
        let recentName = "agg-\(HistoryFormat.monthKey(recent)).json"
        let ancientName = "agg-\(HistoryFormat.monthKey(ancient)).json"
        try writeAgg(recentName, hour: recent, socAvg: 55)
        try writeAgg(ancientName, hour: ancient, socAvg: 55)
        var copies: [String] = ["agg-2026-9.json"]
        for ts in [recent, ancient] {
            for suffix in [" copy", " 2", ".bad", "-old"] {
                copies.append("agg-\(HistoryFormat.monthKey(ts))\(suffix).json")
            }
        }
        for name in copies { try writeAgg(name, hour: recent, socAvg: 55) }
        let before = try copies.map { try Data(contentsOf: url($0)) }

        store().runMaintenance()

        XCTAssertTrue(exists(recentName), "the recent month is kept")
        XCTAssertFalse(exists(ancientName), "the ancient month is pruned (normal retention)")
        for (name, bytes) in zip(copies, before) {
            XCTAssertEqual(try? Data(contentsOf: url(name)), bytes, "\(name) is not the store's file")
        }
    }

    func testACopiedRawDayIsNeitherFoldedNorDeleted() throws {
        let old = day0 - 10 * 86400
        let name = "charge-\(HistoryFormat.dayKey(old)) copy.jsonl"
        // The torn tail matters: it is what sends a mis-parsed (epoch 0) file down the release branch.
        try writeRaw(name, [cp(old + 10), cp(old + 20)], tail: "{\"t\":")
        let before = try Data(contentsOf: url(name))

        store().runMaintenance()

        XCTAssertEqual(try? Data(contentsOf: url(name)), before, "the copy is left alone")
        XCTAssertFalse(exists("agg-1970-01.json"))
        XCTAssertFalse(exists("agg-\(HistoryFormat.monthKey(old)).json"), "nothing was folded from it")
    }

    // A regression pin, not a reproduction: the epoch-0 parse also left this file un-named.
    func testARenamedUnreadableMonthIsNotNamed() throws {
        let name = "agg-\(HistoryFormat.monthKey(day0 - 62 * 86400)).bad.json"
        try "{".write(to: url(name), atomically: true, encoding: .utf8)
        let s = store()
        s.refreshUnreadableHistory()
        XCTAssertTrue(s.unreadableAggregateMonths.isEmpty)
    }

    // A regression pin, not a reproduction: the old merge passed or failed with the listing order.
    func testAllAggregatesIgnoresACopy() throws {
        let month = HistoryFormat.monthKey(day0)
        try writeAgg("agg-\(month).json", hour: day0, socAvg: 50)
        try writeAgg("agg-\(month) copy.json", hour: day0, socAvg: 99)
        XCTAssertEqual(store().allAggregates()[String(day0)]?.socAvg, 50)
    }
}
