import XCTest
@testable import Battery

/// Spec 33 / G-14 C: the Razer report layout and the reader over a fake transport. No HID is touched.
final class RazerProtocolTests: XCTestCase {

    private func fake(level: UInt8? = 45, charging: UInt8? = 1, status: UInt8 = 0x02,
                      access: RazerAccess = .granted, present: Bool = true) -> FakeRazerHIDTransport {
        var replies: [UInt8: [UInt8]] = [:]
        if let level { replies[0x80] = FakeRazerHIDTransport.reply(commandID: 0x80, value: level, status: status) }
        if let charging { replies[0x84] = FakeRazerHIDTransport.reply(commandID: 0x84, value: charging) }
        return FakeRazerHIDTransport(access: access, present: present, replies: replies)
    }

    private func assertUnread(_ outcome: RazerReadOutcome, file: StaticString = #filePath, line: UInt = #line) {
        guard case .unread = outcome else { return XCTFail("expected .unread, got \(outcome)", file: file, line: line) }
    }

    func testBatteryRequestBytes() {
        let r = RazerProtocol.request(commandClass: 0x07, commandID: 0x80, dataSize: 0x02, transactionID: 0x1f)
        XCTAssertEqual(r.count, 90); XCTAssertEqual(r[1], 0x1f); XCTAssertEqual(r[5], 0x02)
        XCTAssertEqual(r[6], 0x07); XCTAssertEqual(r[7], 0x80); XCTAssertEqual(r[88], 0x02 ^ 0x07 ^ 0x80)
        XCTAssertEqual(r[0], 0); XCTAssertEqual(r[89], 0)
    }

    func testParseOk() {
        let reply = FakeRazerHIDTransport.reply(commandID: 0x80, value: 45)
        guard case .ok(let args) = RazerProtocol.parse(reply, commandClass: 0x07, commandID: 0x80, transactionID: 0x1f) else {
            return XCTFail("expected .ok")
        }
        XCTAssertEqual(args.count, 80)
        XCTAssertEqual(args[1], 45)
        XCTAssertEqual(RazerProtocol.percent(fromLevel: 45), 18)   // G-14 probe
        XCTAssertEqual(RazerProtocol.percent(fromLevel: 255), 100)
    }

    func testParseMismatched() {
        let reply = FakeRazerHIDTransport.reply(commandID: 0x84, value: 1)
        XCTAssertEqual(RazerProtocol.parse(reply, commandClass: 0x07, commandID: 0x80, transactionID: 0x1f), .mismatched)
    }

    func testParseShortIsMalformed() {
        let reply = Array(FakeRazerHIDTransport.reply(commandID: 0x80, value: 45).prefix(89))
        XCTAssertEqual(RazerProtocol.parse(reply, commandClass: 0x07, commandID: 0x80, transactionID: 0x1f), .malformed)
        XCTAssertEqual(RazerProtocol.parse([], commandClass: 0x07, commandID: 0x80, transactionID: 0x1f), .malformed)
    }

    func testParseStatuses() {
        func parse(_ status: UInt8) -> RazerProtocol.Reply {
            RazerProtocol.parse(FakeRazerHIDTransport.reply(commandID: 0x80, value: 45, status: status),
                                commandClass: 0x07, commandID: 0x80, transactionID: 0x1f)
        }
        XCTAssertEqual(parse(0x01), .busy)
        for status: UInt8 in [0x00, 0x03, 0x04, 0x05] {
            XCTAssertEqual(parse(status), .failed(status: status))
        }
    }

    func testWrongTransactionIDIsUnread() {
        let reply = FakeRazerHIDTransport.reply(commandID: 0x80, value: 45, transactionID: 0xff)
        XCTAssertEqual(RazerProtocol.parse(reply, commandClass: 0x07, commandID: 0x80, transactionID: 0x1f),
                       .mismatched)
        assertUnread(RazerBatteryReader(transport: FakeRazerHIDTransport(replies: [0x80: reply])).read())
    }

    func testBadChecksumIsUnread() {
        var reply = FakeRazerHIDTransport.reply(commandID: 0x80, value: 45)
        reply[88] ^= 0xff
        XCTAssertEqual(RazerProtocol.parse(reply, commandClass: 0x07, commandID: 0x80, transactionID: 0x1f),
                       .malformed)
        assertUnread(RazerBatteryReader(transport: FakeRazerHIDTransport(replies: [0x80: reply])).read())
    }

    func testLevelOneReadsOnePercent() {
        XCTAssertEqual(RazerProtocol.percent(fromLevel: 1), 1)
        XCTAssertEqual(RazerProtocol.percent(fromLevel: 0), 0)
        XCTAssertEqual(RazerBatteryReader(transport: fake(level: 1)).read(), .reading(percent: 1, charging: true))
    }

    func testChecksumOfShortArrayIsZero() {
        XCTAssertEqual(RazerProtocol.checksum([1, 2, 3]), 0)
    }

    func testZeroLevelIsUnread() {
        assertUnread(RazerBatteryReader(transport: fake(level: 0)).read())
    }

    func testBusyIsUnread() {
        assertUnread(RazerBatteryReader(transport: fake(status: 0x01)).read())
    }

    func testFailedExchangeIsUnread() {
        assertUnread(RazerBatteryReader(transport: fake(level: nil)).read())
    }

    func testNoAccessNeverQueries() {
        for access in [RazerAccess.notDetermined, .denied] {
            let transport = fake(access: access)
            assertUnread(RazerBatteryReader(transport: transport).read())
            XCTAssertEqual(transport.exchangeCount, 0)
        }
    }

    func testAbsentReceiver() {
        let transport = fake(present: false)
        XCTAssertEqual(RazerBatteryReader(transport: transport).read(), .absent)
        XCTAssertEqual(transport.exchangeCount, 0)
    }

    func testReadingSendsOnlyTheTwoGetQueries() {
        let transport = fake()
        XCTAssertEqual(RazerBatteryReader(transport: transport).read(), .reading(percent: 18, charging: true))
        XCTAssertEqual(transport.requests, [
            RazerProtocol.request(commandClass: 0x07, commandID: 0x80, dataSize: 0x02, transactionID: 0x1f),
            RazerProtocol.request(commandClass: 0x07, commandID: 0x84, dataSize: 0x02, transactionID: 0x1f),
        ])
    }

    func testNotCharging() {
        XCTAssertEqual(RazerBatteryReader(transport: fake(charging: 0)).read(),
                       .reading(percent: 18, charging: false))
    }

    func testChargingUnknownWhenSecondQueryFails() {
        XCTAssertEqual(RazerBatteryReader(transport: fake(charging: nil)).read(),
                       .reading(percent: 18, charging: nil))
    }

    func testAsDevice() {
        let reader = RazerBatteryReader(transport: fake())
        let device = reader.asDevice(.reading(percent: 18, charging: true), asOf: 1000)
        XCTAssertEqual(device, DeviceBattery(id: "razer:1532:0088", name: "Razer Basilisk Ultimate",
                                             deviceClass: .mouse,
                                             components: [DeviceBatteryComponent(label: nil, percent: 18,
                                                                                 charging: true)],
                                             address: nil, asOf: 1000))
        XCTAssertNil(reader.asDevice(.absent, asOf: 1000))
        XCTAssertNil(reader.asDevice(.unread("x"), asOf: 1000))
    }
}
