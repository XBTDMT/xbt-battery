import XCTest
@testable import Battery

/// Spec 33: the banner wording the owner picked (1-B, 2-A, 4-B), asserted word for word.
final class DeviceAlertCopyTests: XCTestCase {

    private func reading(_ name: String, _ deviceClass: DeviceClass, _ percent: Int,
                         part: DeviceAlertPart = .single, budLabel: String? = nil) -> DeviceAlertReading {
        DeviceAlertReading(deviceID: "ID", name: name, deviceClass: deviceClass, part: part,
                           percent: percent, charging: nil, lowWarnLevel: nil, budLabel: budLabel)
    }

    private func assertPlan(_ event: DeviceAlertEvent, title: String, body: String, suffix: String,
                            sound: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let p = DeviceAlertCopy.plan(for: event)
        let r: DeviceAlertReading
        switch event {
        case .low(let x), .veryLow(let x), .charging(let x), .charged(let x): r = x
        }
        XCTAssertEqual(p.title, title, file: file, line: line)
        XCTAssertEqual(p.body, body, file: file, line: line)
        XCTAssertEqual(p.identifier, "device.ID.\(suffix)", file: file, line: line)
        XCTAssertEqual(p.threadIdentifier, "device.ID", file: file, line: line)
        XCTAssertEqual(p.playsSound, sound, file: file, line: line)
        XCTAssertEqual(p.thumbnailSymbol, DeviceIcon.symbol(for: r.deviceClass, name: r.name),
                       file: file, line: line)
    }

    // MARK: - low / very low, single

    func testAirPodsMaxLow() {
        assertPlan(.low(reading("AirPods Max", .airpodsMax, 18)), title: "AirPods Max battery low",
                   body: "18% — charge them soon", suffix: "single.low", sound: true)
    }

    func testAirPodsMaxVeryLow() {
        assertPlan(.veryLow(reading("AirPods Max", .airpodsMax, 8)), title: "AirPods Max battery very low",
                   body: "8% — charge them now", suffix: "single.verylow", sound: true)
    }

    func testMouseLowSaysIt() {
        assertPlan(.low(reading("Magic Mouse", .mouse, 19)), title: "Magic Mouse battery low",
                   body: "19% — charge it soon", suffix: "single.low", sound: true)
    }

    func testMouseVeryLowSaysIt() {
        assertPlan(.veryLow(reading("Magic Mouse", .mouse, 9)), title: "Magic Mouse battery very low",
                   body: "9% — charge it now", suffix: "single.verylow", sound: true)
    }

    func testOnlyHeadphoneClassesArePlural() {
        let plural: [DeviceClass] = [.airpods, .airpodsMax, .headphones]
        for deviceClass in DeviceClass.allCases {
            let isPlural = plural.contains(deviceClass)
            let r = reading("X", deviceClass, 15)
            XCTAssertEqual(DeviceAlertCopy.plan(for: .low(r)).body,
                           "15% — charge \(isPlural ? "them" : "it") soon", "\(deviceClass)")
            XCTAssertEqual(DeviceAlertCopy.plan(for: .charging(r)).title,
                           "X \(isPlural ? "are" : "is") charging", "\(deviceClass)")
            XCTAssertEqual(DeviceAlertCopy.plan(for: .charged(r)).title,
                           "X \(isPlural ? "are" : "is") fully charged", "\(deviceClass)")
        }
    }

    // MARK: - case

    func testCaseLow() {
        assertPlan(.low(reading("AirPods Pro", .airpods, 15, part: .caseBattery)),
                   title: "AirPods Pro case is low", body: "15% — charge the case soon",
                   suffix: "case.low", sound: true)
    }

    func testCaseVeryLow() {
        assertPlan(.veryLow(reading("AirPods Pro", .airpods, 7, part: .caseBattery)),
                   title: "AirPods Pro case is very low", body: "7% — charge the case now",
                   suffix: "case.verylow", sound: true)
    }

    func testCaseCharging() {
        assertPlan(.charging(reading("AirPods Pro", .airpods, 15, part: .caseBattery)),
                   title: "AirPods Pro case is charging", body: "15% now",
                   suffix: "case.charging", sound: false)
    }

    func testCaseCharged() {
        assertPlan(.charged(reading("AirPods Pro", .airpods, 100, part: .caseBattery)),
                   title: "AirPods Pro case is fully charged", body: "100% — ready to use",
                   suffix: "case.charged", sound: false)
    }

    // MARK: - buds

    func testBudsLowNamesTheBud() {
        assertPlan(.low(reading("AirPods Pro", .airpods, 18, part: .buds, budLabel: "Left")),
                   title: "AirPods Pro battery low", body: "Left bud is low — put them in the case",
                   suffix: "buds.low", sound: true)
    }

    func testBudsVeryLowNamesTheBud() {
        assertPlan(.veryLow(reading("AirPods Pro", .airpods, 8, part: .buds, budLabel: "Right")),
                   title: "AirPods Pro battery very low",
                   body: "Right bud is very low — put them in the case", suffix: "buds.verylow", sound: true)
    }

    func testBudsWithoutALabel() {
        assertPlan(.low(reading("AirPods Pro", .airpods, 18, part: .buds)),
                   title: "AirPods Pro battery low", body: "Buds are low — put them in the case",
                   suffix: "buds.low", sound: true)
        assertPlan(.veryLow(reading("AirPods Pro", .airpods, 8, part: .buds)),
                   title: "AirPods Pro battery very low", body: "Buds are very low — put them in the case",
                   suffix: "buds.verylow", sound: true)
    }

    func testBudsChargingAndCharged() {
        assertPlan(.charging(reading("AirPods Pro", .airpods, 40, part: .buds, budLabel: "Left")),
                   title: "AirPods Pro are charging", body: "40% now", suffix: "buds.charging", sound: false)
        assertPlan(.charged(reading("AirPods Pro", .airpods, 100, part: .buds, budLabel: "Left")),
                   title: "AirPods Pro are fully charged", body: "100% — ready to use",
                   suffix: "buds.charged", sound: false)
    }

    // MARK: - charging / charged, single

    func testChargingIsSilent() {
        assertPlan(.charging(reading("AirPods Max", .airpodsMax, 18)), title: "AirPods Max are charging",
                   body: "18% now", suffix: "single.charging", sound: false)
    }

    func testMouseCharging() {
        assertPlan(.charging(reading("Magic Mouse", .mouse, 30)), title: "Magic Mouse is charging",
                   body: "30% now", suffix: "single.charging", sound: false)
    }

    func testAirPodsMaxCharged() {
        assertPlan(.charged(reading("AirPods Max", .airpodsMax, 100)), title: "AirPods Max are fully charged",
                   body: "100% — ready to use", suffix: "single.charged", sound: false)
    }

    func testMouseCharged() {
        assertPlan(.charged(reading("Magic Mouse", .mouse, 100)), title: "Magic Mouse is fully charged",
                   body: "100% — ready to use", suffix: "single.charged", sound: false)
    }

    // MARK: - cooldown

    func testCooldowns() {
        let r = reading("Magic Mouse", .mouse, 9)
        XCTAssertEqual(DeviceAlertCopy.cooldown(for: .low(r)), 1800)
        XCTAssertEqual(DeviceAlertCopy.cooldown(for: .veryLow(r)), 1800)
        XCTAssertEqual(DeviceAlertCopy.cooldown(for: .charging(r)), 300)
        XCTAssertEqual(DeviceAlertCopy.cooldown(for: .charged(r)), 300)
    }
}
