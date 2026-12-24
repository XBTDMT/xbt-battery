import Foundation

/// Spec 33 §1: the background device read, driven by the monitor's tick (no timer of its own). Accessories
/// are read in process on every tick; the opt-in Razer mouse at most every `razerInterval`, off the main
/// thread. Only a successful read is reported: the alert rules take a source's first report as its silent
/// seeding, so a failed read must never reach them. The one exception is the deliberate empty Razer
/// report of `tick()`.
@MainActor
final class DeviceWatcher {

    private let accessories: any AccessoryPowerSourceReading
    private let razer: RazerBatteryReader?
    private let razerEnabled: () -> Bool
    private let notificationsEnabled: () -> Bool
    private let logStuck: (Int) -> Void
    private let now: () -> Date
    private let razerInterval: TimeInterval

    private var lastRazerStart: Date?
    private var razerInFlight = false
    private var razerStuckLogged = false
    private var hasTicked = false
    private static let razerStuckAfter: TimeInterval = 30
    /// The latest Razer read, finished once its outcome has been handled. For tests to await.
    private(set) var razerRead: Task<Void, Never>?

    var onReadings: (([DeviceAlertReading], DeviceAlertSource) -> Void)?

    init(accessories: any AccessoryPowerSourceReading, razer: RazerBatteryReader?,
         razerEnabled: @escaping () -> Bool, notificationsEnabled: @escaping () -> Bool,
         now: @escaping () -> Date = { Date() }, razerInterval: TimeInterval = 300,
         logStuck: @escaping (Int) -> Void = { NSLog("battery_app: razer stuck %d s", $0) }) {
        self.accessories = accessories
        self.razer = razer
        self.razerEnabled = razerEnabled
        self.notificationsEnabled = notificationsEnabled
        self.logStuck = logStuck
        self.now = now
        self.razerInterval = razerInterval
    }

    func tick() {
        // The one sanctioned empty report: with the switch off at the first tick, the Razer source is
        // seeded empty, so a mouse first read after opt-in counts as newly appearing (one low notice if it
        // is already low). With the switch on, the first successful read seeds silently (relaunch safety).
        if !hasTicked {
            hasTicked = true
            if !razerEnabled() { onReadings?([], .razer) }
        }
        if case .read(let rows) = accessories.read() {
            let devices = DeviceMerge.merge(accessories: rows, ioreg: [], asOf: Int(now().timeIntervalSince1970))
            onReadings?(DeviceAlertRules.readings(from: devices), .accessories)
        }
        readRazerIfDue()
    }

    private func readRazerIfDue() {
        let start = now()
        if razerInFlight {
            // A hung read is never restarted; it is logged once.
            if let last = lastRazerStart, !razerStuckLogged, start.timeIntervalSince(last) > Self.razerStuckAfter {
                razerStuckLogged = true
                logStuck(Int(start.timeIntervalSince(last)))
            }
            return
        }
        // No read while notifications are off: nothing could be posted.
        guard let razer, notificationsEnabled(), razerEnabled() else { return }
        // `abs` (QA round 1, T4): a clock set back must not hold the next read for hours.
        if let last = lastRazerStart, abs(start.timeIntervalSince(last)) < razerInterval { return }
        lastRazerStart = start
        razerInFlight = true
        razerRead = Task { [weak self] in
            // `read()` blocks while the mouse answers, so it gets a GCD thread, not a cooperative one.
            let outcome = await withCheckedContinuation { (done: CheckedContinuation<RazerReadOutcome, Never>) in
                DispatchQueue.global(qos: .utility).async { done.resume(returning: razer.read()) }
            }
            self?.finishRazerRead(outcome, from: razer)
        }
    }

    private func finishRazerRead(_ outcome: RazerReadOutcome, from razer: RazerBatteryReader) {
        razerInFlight = false
        razerStuckLogged = false
        NSLog("battery_app: razer %@", Self.logLine(outcome))
        // The switch may have gone off while the mouse was answering: log it, post nothing.
        guard razerEnabled() else { return }
        guard let device = razer.asDevice(outcome, asOf: Int(now().timeIntervalSince1970)) else { return }
        onReadings?(DeviceAlertRules.readings(from: [device]), .razer)
    }

    /// One line per outcome, so a permission problem can be told from a protocol problem in the log.
    static func logLine(_ outcome: RazerReadOutcome) -> String {
        switch outcome {
        case .reading(let percent, let charging):
            let state = switch charging {
            case true?:  "charging"
            case false?: "not charging"
            case nil:    "charging unread"
            }
            return "reading: \(percent)%, \(state)"
        case .absent:           return "absent"
        case .unread(let why):  return "unread: \(why)"
        }
    }
}
