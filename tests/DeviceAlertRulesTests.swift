import XCTest

/// Spec 33 §3: the pure per-device/part latch.
final class DeviceAlertRulesTests: XCTestCase {
    private var rules = DeviceAlertRules()
    private let on = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: nil)

    private func r(_ p: Int, charging: Bool? = false, part: DeviceAlertPart = .single,
                   warn: Int? = nil) -> DeviceAlertReading {
        r("A", p, charging: charging, part: part, warn: warn)
    }

    private func r(_ id: String, _ p: Int, charging: Bool? = false, part: DeviceAlertPart = .single,
                   warn: Int? = nil) -> DeviceAlertReading {
        DeviceAlertReading(deviceID: id, name: "Magic Mouse", deviceClass: .mouse, part: part, percent: p,
                           charging: charging, lowWarnLevel: warn, budLabel: nil)
    }

    private func see(_ readings: [DeviceAlertReading], from source: DeviceAlertSource = .accessories,
                     settings: DeviceAlertSettings? = nil) -> [DeviceAlertEvent] {
        rules.observe(readings, from: source, settings: settings ?? on)
    }

    func testSeedingIsSilent() {
        XCTAssertEqual(see([r(15)]), [])
        XCTAssertEqual(see([r(14)]), [])
    }

    func testCrossingDownFiresLowOnce() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(20)]), [.low(r(20))])
        XCTAssertEqual(see([r(19)]), [])
    }

    func testBouncingPercentNotifiesOnce() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(20)]), [.low(r(20))])
        XCTAssertEqual(see([r(21)]), [])
        XCTAssertEqual(see([r(20)]), [])
        XCTAssertEqual(see([r(19)]), [])
    }

    func testRearmsAtLevelPlusFive() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(20)]), [.low(r(20))])
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(20)]), [.low(r(20))])
    }

    func testVeryLowAtTen() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(19)]), [.low(r(19))])
        XCTAssertEqual(see([r(10)]), [.veryLow(r(10))])
    }

    func testJumpPastBothGivesOnlyVeryLow() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([r(9)]), [.veryLow(r(9))])
    }

    func testThresholdAtVeryLowGivesOneNotice() {
        let ten = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: 10)
        XCTAssertEqual(see([r(25)], settings: ten), [])
        XCTAssertEqual(see([r(10)], settings: ten), [.veryLow(r(10))])
        XCTAssertEqual(see([r(9)], settings: ten), [])
    }

    func testDeviceWarnLevelUsedWhenNoSetting() {
        XCTAssertEqual(see([r(35, warn: 30)]), [])
        XCTAssertEqual(see([r(30, warn: 30)]), [.low(r(30, warn: 30))])
    }

    func testNewDeviceAlreadyLowFiresOnce() {
        XCTAssertEqual(see([r("A", 50)]), [])
        XCTAssertEqual(see([r("A", 50), r("B", 15)]), [.low(r("B", 15))])
        XCTAssertEqual(see([r("A", 50), r("B", 15)]), [])
    }

    func testEmptyAndMissingReadsChangeNothing() {
        XCTAssertEqual(see([r(25)]), [])
        XCTAssertEqual(see([]), [])
        XCTAssertEqual(see([r(20)]), [.low(r(20))])
    }

    func testNilToTrueIsNotAStart() {
        XCTAssertEqual(see([r(50, charging: nil)]), [])
        XCTAssertEqual(see([r(50, charging: true)]), [])
    }

    func testFalseToTrueStartsCharging() {
        XCTAssertEqual(see([r(50, charging: false)]), [])
        XCTAssertEqual(see([r(50, charging: true)]), [.charging(r(50, charging: true))])
    }

    func testFailedReadBetweenTwoGoodOnes() {
        XCTAssertEqual(see([r(50, charging: false)]), [])
        XCTAssertEqual(see([]), [])
        XCTAssertEqual(see([r(50, charging: true)]), [.charging(r(50, charging: true))])
        XCTAssertEqual(see([r(50, charging: nil)]), [])
        XCTAssertEqual(see([r(50, charging: true)]), [])
    }

    func testChargedOncePerEpisode() {
        XCTAssertEqual(see([r(90, charging: false)]), [])
        XCTAssertEqual(see([r(91, charging: true)]), [.charging(r(91, charging: true))])
        XCTAssertEqual(see([r(100, charging: true)]), [.charged(r(100, charging: true))])
        XCTAssertEqual(see([r(100, charging: false)]), [])
    }

    func testChargingSuppressesLow() {
        XCTAssertEqual(see([r(25, charging: false)]), [])
        XCTAssertEqual(see([r(18, charging: true)]), [.charging(r(18, charging: true))])
        XCTAssertEqual(see([r(17, charging: false)]), [.low(r(17))])
    }

    func testUnknownChargingAfterChargingDoesNotPostLow() {
        let lowOnly = DeviceAlertSettings(lowEnabled: true, chargingEnabled: false, lowThreshold: nil)
        XCTAssertEqual(see([r(30, charging: false)], settings: lowOnly), [])
        XCTAssertEqual(see([r(18, charging: true)], settings: lowOnly), [])
        XCTAssertEqual(see([r(18, charging: nil)], settings: lowOnly), [])
    }

    func testOneBudInCaseStillWarnsForTheBudInUse() {
        func pods(left: Int) -> [DeviceAlertReading] {
            DeviceAlertRules.readings(from: [DeviceBattery(id: "P", name: "AirPods Pro", deviceClass: .airpods,
                                                           components: [
                DeviceBatteryComponent(label: "Left", percent: left, charging: false),
                DeviceBatteryComponent(label: "Right", percent: 60, charging: true),
            ], address: nil, asOf: 0)])
        }
        XCTAssertEqual(see(pods(left: 25)), [])
        XCTAssertEqual(see(pods(left: 25)), [])
        XCTAssertEqual(see(pods(left: 15)), [.low(DeviceAlertReading(
            deviceID: "P", name: "AirPods Pro", deviceClass: .airpods, part: .buds, percent: 15,
            charging: false, lowWarnLevel: nil, budLabel: "Left", otherBudPercent: 60))])
        XCTAssertEqual(see(pods(left: 15)), [])
    }

    func testZeroPercentAccessoryIsUnreadForAlerts() {
        func mouse(_ percent: Int) -> [DeviceAlertReading] {
            DeviceAlertRules.readings(from: [DeviceBattery(id: "M", name: "Magic Mouse", deviceClass: .mouse,
                components: [DeviceBatteryComponent(label: nil, percent: percent, charging: false)],
                address: nil, asOf: 0)])
        }
        XCTAssertEqual(see(mouse(50)), [])
        XCTAssertEqual(see(mouse(0)), [])
    }

    func testSettingsFilterButStateUpdates() {
        let lowOff = DeviceAlertSettings(lowEnabled: false, chargingEnabled: true, lowThreshold: nil)
        XCTAssertEqual(see([r(25)], settings: lowOff), [])
        XCTAssertEqual(see([r(19)], settings: lowOff), [])
        XCTAssertEqual(see([r(18)]), [])
    }

    func testSameNameDevicesKeepSeparateLatches() {
        XCTAssertEqual(see([r("A", 25), r("B", 25)]), [])
        XCTAssertEqual(see([r("A", 19)]), [.low(r("A", 19))])
        XCTAssertEqual(see([r("B", 19)]), [.low(r("B", 19))])
    }

    func testBudsAndCaseAreSeparate() {
        let pods = DeviceBattery(id: "P", name: "AirPods Pro", deviceClass: .airpods, components: [
            DeviceBatteryComponent(label: "Case", percent: 15, charging: false),
            DeviceBatteryComponent(label: "Left", percent: 40, charging: false),
            DeviceBatteryComponent(label: "Right", percent: 30, charging: false),
        ], address: nil, asOf: 0)
        XCTAssertEqual(DeviceAlertRules.readings(from: [pods]), [
            DeviceAlertReading(deviceID: "P", name: "AirPods Pro", deviceClass: .airpods, part: .caseBattery,
                               percent: 15, charging: false, lowWarnLevel: nil, budLabel: nil),
            DeviceAlertReading(deviceID: "P", name: "AirPods Pro", deviceClass: .airpods, part: .buds,
                               percent: 30, charging: false, lowWarnLevel: nil, budLabel: "Right", otherBudPercent: 40),
        ])
    }

    /// Charging is the lower present bud's own value; on a tie, Left's.
    func testBudChargingComesFromTheLowerBud() {
        func buds(_ parts: [(String, Bool?)]) -> [Bool?] {
            let d = DeviceBattery(id: "P", name: "AirPods Pro", deviceClass: .airpods, components: parts.map {
                DeviceBatteryComponent(label: $0.0, percent: 50, charging: $0.1)
            }, address: nil, asOf: 0)
            return DeviceAlertRules.readings(from: [d]).map(\.charging)
        }
        XCTAssertEqual(buds([("Left", nil), ("Right", true)]), [nil])
        XCTAssertEqual(buds([("Left", false), ("Right", false)]), [false])
        XCTAssertEqual(buds([("Left", false), ("Right", nil)]), [false])
        XCTAssertEqual(buds([("Left", false)]), [false])
        XCTAssertEqual(buds([("Right", nil)]), [nil])
        XCTAssertEqual(buds([("Left", nil), ("Right", nil)]), [nil])
    }

    func testOneBudPresentStillReportsNotCharging() {
        let d = DeviceBattery(id: "P", name: "AirPods Pro", deviceClass: .airpods, components: [
            DeviceBatteryComponent(label: "Left", percent: 30, charging: false),
        ], address: nil, asOf: 0)
        XCTAssertEqual(DeviceAlertRules.readings(from: [d]), [
            DeviceAlertReading(deviceID: "P", name: "AirPods Pro", deviceClass: .airpods, part: .buds,
                               percent: 30, charging: false, lowWarnLevel: nil, budLabel: "Left"),
        ])
    }

    func testNewPartAlreadyFullWhileChargingIsSilent() {
        XCTAssertEqual(see([r("A", 50)]), [])
        XCTAssertEqual(see([r("B", 100, charging: true)]), [])
        XCTAssertEqual(see([r("B", 100, charging: true)]), [])
    }

    /// nil label → single; "case" in any case → case; an unknown label is skipped; warn level carries over.
    func testReadingsMapsLabelsAndSkipsUnknownOnes() {
        let d = DeviceBattery(id: "D", name: "Thing", deviceClass: .generic, components: [
            DeviceBatteryComponent(label: "CASE", percent: 60, charging: nil),
            DeviceBatteryComponent(label: "Stylus", percent: 5, charging: false),
            DeviceBatteryComponent(label: nil, percent: 70, charging: true, lowWarnLevel: 30),
        ], address: nil, asOf: 0)
        XCTAssertEqual(DeviceAlertRules.readings(from: [d]), [
            DeviceAlertReading(deviceID: "D", name: "Thing", deviceClass: .generic, part: .caseBattery,
                               percent: 60, charging: nil, lowWarnLevel: nil, budLabel: nil),
            DeviceAlertReading(deviceID: "D", name: "Thing", deviceClass: .generic, part: .single,
                               percent: 70, charging: true, lowWarnLevel: 30, budLabel: nil),
        ])
    }

    func testDuplicatePartInOneDeviceIsUnread() {
        let d = DeviceBattery(id: "name:Magic Mouse", name: "Magic Mouse", deviceClass: .mouse, components: [
            DeviceBatteryComponent(label: nil, percent: 60, charging: false),
            DeviceBatteryComponent(label: nil, percent: 15, charging: false),
        ], address: nil, asOf: 0)
        let readings = DeviceAlertRules.readings(from: [d])
        XCTAssertEqual(readings.filter { $0.part == .single }, [])
        XCTAssertEqual(see(readings), [])
        XCTAssertEqual(see(readings), [])
        XCTAssertEqual(see(readings), [])
    }

    func testSourcesSeedIndependently() {
        XCTAssertEqual(see([r(50)]), [])
        XCTAssertEqual(see([r("R", 15)], from: .razer), [])
    }
    // MARK: - QA round 1, D1: "charging" once per episode, and only below 100

    func testChargingAtFullDoesNotPost() {
        XCTAssertEqual(see([r(100, charging: false)]), [])
        XCTAssertEqual(see([r(100, charging: true)]), [], "a full device flipping to charging is no news")
    }

    func testATrickleBetween99And100PostsOnce() {
        XCTAssertEqual(see([r(90, charging: false)]), [])
        XCTAssertEqual(see([r(95, charging: true)]), [.charging(r(95, charging: true))])
        XCTAssertEqual(see([r(100, charging: false)]), [.charged(r(100, charging: false))])
        for _ in 0..<3 {
            XCTAssertEqual(see([r(99, charging: true)]), [], "still the same episode")
            XCTAssertEqual(see([r(100, charging: false)]), [])
        }
    }

    func testANotChargingReadBelowFullEndsTheEpisode() {
        XCTAssertEqual(see([r(50, charging: false)]), [])
        XCTAssertEqual(see([r(60, charging: true)]), [.charging(r(60, charging: true))])
        XCTAssertEqual(see([r(70, charging: false)]), [])
        XCTAssertEqual(see([r(71, charging: true)]), [.charging(r(71, charging: true))], "a new episode")
    }

    func testADeviceThatGoesAwayEndsTheEpisode() {
        XCTAssertEqual(see([r(90, charging: false), r("B", 50)]), [])
        XCTAssertEqual(see([r(95, charging: true), r("B", 50)]), [.charging(r(95, charging: true))])
        XCTAssertEqual(see([r(100, charging: false), r("B", 50)]), [.charged(r(100, charging: false))])
        XCTAssertEqual(see([r("B", 50)]), [], "A went away")
        XCTAssertEqual(see([r(100, charging: false), r("B", 50)]), [])
        XCTAssertEqual(see([r(99, charging: true), r("B", 50)]), [.charging(r(99, charging: true))],
                       "back after going away: a new episode")
    }

    func testAnotherSourcesReadDoesNotEndTheEpisode() {
        XCTAssertEqual(see([r(90, charging: false)]), [])
        XCTAssertEqual(see([r("R", 50)], from: .razer), [])
        XCTAssertEqual(see([r(95, charging: true)]), [.charging(r(95, charging: true))])
        XCTAssertEqual(see([r(100, charging: false)]), [.charged(r(100, charging: false))])
        XCTAssertEqual(see([r("R", 50)], from: .razer), [], "a Razer read says nothing about accessory A")
        XCTAssertEqual(see([r(99, charging: true)]), [])
    }
    // MARK: - QA round 1: threshold precedence — the user's threshold wins over the device's warn level

    func testTheUsersThresholdWinsOverTheDeviceWarnLevel() {
        let thirty = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: 30)
        XCTAssertEqual(see([r(40, warn: 15)], settings: thirty), [])
        XCTAssertEqual(see([r(28, warn: 15)], settings: thirty), [.low(r(28, warn: 15))],
                       "fires at the user's 30, not the device's 15")

        rules = DeviceAlertRules()
        let fifteen = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: 15)
        XCTAssertEqual(see([r(40, warn: 30)], settings: fifteen), [])
        XCTAssertEqual(see([r(25, warn: 30)], settings: fifteen), [], "the device's 30 is not used")
        XCTAssertEqual(see([r(15, warn: 30)], settings: fifteen), [.low(r(15, warn: 30))])
    }

    // MARK: wave D fix round 1 (review M-3): "them" when both buds are low, from live readings

    private func pods(left: Int, right: Int) -> DeviceBattery {
        DeviceBattery(id: "P", name: "AirPods Pro", deviceClass: .airpods, components: [
            DeviceBatteryComponent(label: "Left", percent: left, charging: false),
            DeviceBatteryComponent(label: "Right", percent: right, charging: false),
        ], address: nil, asOf: 0)
    }

    private func bodies(_ events: [DeviceAlertEvent]) -> [String] { events.map { DeviceAlertCopy.plan(for: $0).body } }

    func testBothBudsLowSaysPutThemInTheCase() {
        XCTAssertEqual(see(DeviceAlertRules.readings(from: [pods(left: 60, right: 70)])), [])
        XCTAssertEqual(bodies(see(DeviceAlertRules.readings(from: [pods(left: 12, right: 15)]))),
                       ["Buds are low — put them in the case"])
    }

    func testOneBudLowNamesItAndSaysIt() {
        XCTAssertEqual(see(DeviceAlertRules.readings(from: [pods(left: 60, right: 70)])), [])
        XCTAssertEqual(bodies(see(DeviceAlertRules.readings(from: [pods(left: 12, right: 60)]))),
                       ["Left bud is low — put it in the case"])
    }

    func testBothBudsVeryLowSaysThem() {
        XCTAssertEqual(see(DeviceAlertRules.readings(from: [pods(left: 60, right: 70)])), [])
        XCTAssertEqual(bodies(see(DeviceAlertRules.readings(from: [pods(left: 8, right: 9)]))),
                       ["Buds are very low — put them in the case"])
    }

    func testBothBudsLowUsesTheUsersLevelForTheOtherBud() {
        let thirty = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: 30)
        XCTAssertEqual(see(DeviceAlertRules.readings(from: [pods(left: 60, right: 70)]), settings: thirty), [])
        XCTAssertEqual(bodies(see(DeviceAlertRules.readings(from: [pods(left: 25, right: 28)]), settings: thirty)),
                       ["Buds are low — put them in the case"], "28 is low at the user's 30")
    }

    // MARK: wave D fix round 1 (review M-9): one low test, shared with the Devices page's order

    func testIsLowIsExactlyWhenAFreshPartWouldAlert() {
        for own in [nil, 5, 15, 35] as [Int?] {
            for user in [nil, 10, 20, 40] as [Int?] {
                for p in 1...100 {
                    var fresh = DeviceAlertRules()
                    let settings = DeviceAlertSettings(lowEnabled: true, chargingEnabled: true, lowThreshold: user)
                    _ = fresh.observe([r(100, warn: own)], from: .accessories, settings: settings)
                    let fired = !fresh.observe([r(p, warn: own)], from: .accessories, settings: settings).isEmpty
                    let level = user ?? own ?? DeviceAlertRules.defaultLowLevel
                    XCTAssertEqual(DeviceAlertRules.isLow(percent: p, level: level), fired, "p \(p) own \(String(describing: own)) user \(String(describing: user))")
                }
            }
        }
        XCTAssertFalse(DeviceAlertRules.isLow(percent: 0, level: 20), "0 % is unread")
    }
}
