import Foundation
@testable import Battery

/// Scripted `RazerHIDTransport`: replies are keyed by command id (request byte 7), an unscripted
/// command answers nil (the report could not be read), and every exchange is recorded. No hardware.
/// `@unchecked Sendable`: all mutable state is read and written under `lock`.
final class FakeRazerHIDTransport: RazerHIDTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _access: RazerAccess
    private var _present: Bool
    private var _replies: [UInt8: [UInt8]]
    private var _requests: [[UInt8]] = []

    init(access: RazerAccess = .granted, present: Bool = true, replies: [UInt8: [UInt8]] = [:]) {
        _access = access
        _present = present
        _replies = replies
    }

    func setAccess(_ access: RazerAccess) { lock.withLock { _access = access } }
    func setPresent(_ present: Bool) { lock.withLock { _present = present } }
    func setReplies(_ replies: [UInt8: [UInt8]]) { lock.withLock { _replies = replies } }

    var requests: [[UInt8]] { lock.withLock { _requests } }
    var exchangeCount: Int { requests.count }

    func access() -> RazerAccess { lock.withLock { _access } }
    func isPresent(_ model: RazerModel) -> Bool { lock.withLock { _present } }
    func exchange(_ request: [UInt8], model: RazerModel) -> [UInt8]? {
        lock.withLock {
            _requests.append(request)
            return _replies[request[7]]
        }
    }

    /// A 90-byte reply to a class 0x07 query: status, echoed class/id, and `value` in args[1].
    static func reply(commandID: UInt8, value: UInt8, status: UInt8 = 0x02,
                      transactionID: UInt8 = 0x1f) -> [UInt8] {
        var r = [UInt8](repeating: 0, count: 90)
        r[0] = status
        r[1] = transactionID
        r[5] = 0x02
        r[6] = 0x07
        r[7] = commandID
        r[9] = value
        r[88] = RazerProtocol.checksum(r)
        return r
    }
}
