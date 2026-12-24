import Foundation

/// Spec 33 / G-14 C: the Razer 90-byte feature report, pure. Battery.app sends GET queries only
/// (class 0x07: battery level 0x80, charging 0x84).
///
/// Layout: byte 0 status (0x00 in a request) · 1 transaction id · 2–4 zero · 5 data size ·
/// 6 command class · 7 command id · 8..<88 arguments · 88 checksum · 89 zero.

struct RazerModel: Equatable, Sendable {
    let vendorID: Int
    let productID: Int
    let name: String
    let transactionID: UInt8

    static let basiliskUltimateReceiver = RazerModel(vendorID: 0x1532, productID: 0x0088,
                                                     name: "Razer Basilisk Ultimate", transactionID: 0x1f)

    var deviceID: String { String(format: "razer:%04x:%04x", vendorID, productID) }
}

enum RazerProtocol {
    static let reportLength = 90

    static let statusBusy: UInt8 = 0x01
    static let statusOK: UInt8 = 0x02

    static func request(commandClass: UInt8, commandID: UInt8, dataSize: UInt8, transactionID: UInt8) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: reportLength)
        report[1] = transactionID
        report[5] = dataSize
        report[6] = commandClass
        report[7] = commandID
        report[88] = checksum(report)
        return report
    }

    /// XOR of bytes 2..<88; 0 for an array too short to hold them (`parse` rejects those by length).
    static func checksum(_ report: [UInt8]) -> UInt8 {
        guard report.count >= 88 else { return 0 }
        return report[2..<88].reduce(0, ^)
    }

    enum Reply: Equatable {
        case ok(args: [UInt8]), busy, failed(status: UInt8), mismatched, malformed
    }

    /// A reply with a wrong length or checksum is damaged. One that does not echo the transaction id, class
    /// and id asked with answers some other question, whatever its status.
    static func parse(_ response: [UInt8], commandClass: UInt8, commandID: UInt8, transactionID: UInt8) -> Reply {
        guard response.count == reportLength, response[88] == checksum(response) else { return .malformed }
        guard response[1] == transactionID, response[6] == commandClass, response[7] == commandID else {
            return .mismatched
        }
        switch response[0] {
        case statusOK:   return .ok(args: Array(response[8..<88]))
        case statusBusy: return .busy
        default:         return .failed(status: response[0])
        }
    }

    /// The level byte is 0...255: (level × 100 / 255), rounded. A non-zero level is at least 1 %, so a real
    /// reading never shows as the "0 %" that a sleeping mouse's level 0 is rejected for.
    static func percent(fromLevel level: UInt8) -> Int {
        guard level > 0 else { return 0 }
        return max(1, (Int(level) * 100 + 127) / 255)
    }
}
