import Foundation
import IOKit.hid

/// Spec 33 / G-14 C: the Razer mouse's battery, asked through its 2.4 GHz receiver (macOS exposes none).
/// Opening the receiver needs Input Monitoring. Nothing here asks for it except
/// `RazerPermission.request()`, which belongs to the Settings switch.

enum RazerAccess: Equatable, Sendable { case granted, denied, notDetermined }

/// Three-state, like every device read: a failed read is never a level.
enum RazerReadOutcome: Equatable, Sendable {
    /// `charging` nil = the level was read but the charging query was not.
    case reading(percent: Int, charging: Bool?)
    /// The receiver is not plugged in.
    case absent
    /// Could not be read. Carries the reason.
    case unread(String)
}

protocol RazerHIDTransport: Sendable {
    func access() -> RazerAccess
    func isPresent(_ model: RazerModel) -> Bool
    /// nil = the report could not be sent or read.
    func exchange(_ request: [UInt8], model: RazerModel) -> [UInt8]?
}

/// Blocking (the live transport waits for the mouse): call it off the main thread.
struct RazerBatteryReader: Sendable {
    private let transport: any RazerHIDTransport
    private let model: RazerModel

    private static let powerClass: UInt8 = 0x07
    private static let batteryLevelID: UInt8 = 0x80
    private static let chargingStatusID: UInt8 = 0x84

    init(transport: any RazerHIDTransport, model: RazerModel = .basiliskUltimateReceiver) {
        self.transport = transport
        self.model = model
    }

    func read() -> RazerReadOutcome {
        guard transport.access() == .granted else { return .unread("not granted") }
        guard transport.isPresent(model) else { return .absent }

        let answer = query(Self.batteryLevelID)
        guard case .ok(let battery) = answer else { return .unread(Self.reason(answer)) }
        // A sleeping or switched-off mouse answers level 0: that is no reading, not an empty battery.
        let level = battery[1]
        guard level != 0 else { return .unread("no level (asleep or off)") }

        var charging: Bool?
        if case .ok(let status) = query(Self.chargingStatusID) { charging = status[1] == 1 }
        return .reading(percent: RazerProtocol.percent(fromLevel: level), charging: charging)
    }

    func asDevice(_ outcome: RazerReadOutcome, asOf: Int) -> DeviceBattery? {
        guard case .reading(let percent, let charging) = outcome else { return nil }
        return DeviceBattery(id: model.deviceID, name: model.name, deviceClass: .mouse,
                             components: [DeviceBatteryComponent(label: nil, percent: percent, charging: charging)],
                             address: nil, asOf: asOf)
    }

    /// Why a reply carried no value, as the watcher's log line shows it.
    private static func reason(_ reply: RazerProtocol.Reply?) -> String {
        switch reply {
        case nil:                  return "no reply"
        case .busy:                return "busy"
        case .mismatched:          return "mismatched"
        case .malformed:           return "malformed"
        case .failed(let status):  return String(format: "failed status 0x%02x", status)
        case .ok:                  return "no value"
        }
    }

    /// nil = no reply at all.
    private func query(_ commandID: UInt8) -> RazerProtocol.Reply? {
        let request = RazerProtocol.request(commandClass: Self.powerClass, commandID: commandID,
                                            dataSize: 0x02, transactionID: model.transactionID)
        return transport.exchange(request, model: model).map {
            RazerProtocol.parse($0, commandClass: Self.powerClass, commandID: commandID,
                                transactionID: model.transactionID)
        }
    }
}

enum RazerPermission {
    /// Reads the Input Monitoring state; never prompts.
    static func access() -> RazerAccess {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied:  return .denied
        default:                      return .notDetermined
        }
    }

    /// Shows the system prompt if the user has not decided yet. Settings switch only.
    static func request() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }
}

/// The real receiver. Sendable with no stored state: every IOKit object is made, used and dropped inside
/// one call, and the device is opened per exchange and closed afterwards.
struct LiveRazerHIDTransport: RazerHIDTransport {
    func access() -> RazerAccess { RazerPermission.access() }

    /// Enumerates only; opens nothing.
    func isPresent(_ model: RazerModel) -> Bool {
        withInterface(model) { _ in true } ?? false
    }

    func exchange(_ request: [UInt8], model: RazerModel) -> [UInt8]? {
        withInterface(model) { device -> [UInt8]? in
            let none = IOOptionBits(kIOHIDOptionsTypeNone)
            guard IOHIDDeviceOpen(device, none) == kIOReturnSuccess else { return nil }
            defer { IOHIDDeviceClose(device, none) }

            guard IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0,
                                       request, request.count) == kIOReturnSuccess else { return nil }

            var reply: [UInt8]?
            for attempt in 1...4 {
                usleep(useconds_t(60_000 * attempt))
                var buffer = [UInt8](repeating: 0, count: RazerProtocol.reportLength)
                var length = CFIndex(buffer.count)
                guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0,
                                           &buffer, &length) == kIOReturnSuccess else { return nil }
                reply = Array(buffer.prefix(min(max(length, 0), buffer.count)))
                if buffer[0] != RazerProtocol.statusBusy { break }
            }
            return reply     // still busy after the last wait: hand the busy reply to the parser
        } ?? nil
    }

    /// The receiver has several HID interfaces; the one that takes the 90-byte report is the mouse one.
    /// nil = no such interface is plugged in.
    private func withInterface<T>(_ model: RazerModel, _ body: (IOHIDDevice) -> T) -> T? {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: model.vendorID,
            kIOHIDProductIDKey: model.productID,
            kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDPrimaryUsageKey: kHIDUsage_GD_Mouse,
        ] as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              let device = devices.first(where: {
                  IOHIDDeviceGetProperty($0, kIOHIDMaxFeatureReportSizeKey as CFString) as? Int
                      == RazerProtocol.reportLength
              })
        else { return nil }
        return withExtendedLifetime(manager) { body(device) }
    }
}
