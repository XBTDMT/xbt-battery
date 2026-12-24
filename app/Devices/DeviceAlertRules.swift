/// Spec 33 §3: which device notices fire, decided once per crossing for each device and part. Pure.

enum DeviceAlertPart: String, Equatable, Sendable { case single, buds, caseBattery = "case" }

enum DeviceAlertSource: Equatable, Hashable, Sendable { case accessories, razer }

struct DeviceAlertReading: Equatable, Sendable {
    let deviceID: String
    let name: String
    let deviceClass: DeviceClass
    let part: DeviceAlertPart
    let percent: Int
    let charging: Bool?
    let lowWarnLevel: Int?
    /// "Left"/"Right" for the lower bud; nil otherwise — and nil on a buds event when BOTH buds are low (wave D fix
    /// round 1: the copy then says "Buds are low — put them in the case").
    let budLabel: String?
    /// The other bud's percent when both buds read (the buds part only); nil otherwise. `observe` uses it to tell
    /// "both buds are low", which needs the level, from "one bud is low".
    var otherBudPercent: Int? = nil
}

enum DeviceAlertEvent: Equatable, Sendable {
    case low(DeviceAlertReading), veryLow(DeviceAlertReading), charging(DeviceAlertReading), charged(DeviceAlertReading)
}

struct DeviceAlertRules {
    static let defaultLowLevel = 20, veryLowLevel = 10, rearmMargin = 5

    /// THE low test, for a read part (`percent` > 0) not charging: at or below the level, or very low (≤ 10) whatever
    /// the level. Exactly when `advance` posts `.low` or `.veryLow` from a fresh part; the Devices page orders by it.
    static func isLow(percent: Int, level: Int) -> Bool {
        percent > 0 && (percent <= veryLowLevel || percent <= level)
    }
    private static let fullLevel = 100, chargedRearmBelow = 95

    private struct PartState {
        var lowLatched = false
        var veryLowLatched = false
        var lastKnownCharging: Bool?
        var chargingEpisode = false
        var chargedLatched = false
        /// QA round 1, D1: the "charging" notice is told once per charging episode. Set by any charging
        /// read below 100 (seeding included); cleared by a not-charging read below 100 or by the device
        /// going away. A not-charging read AT 100 is a full device on its cable, so it does not end the
        /// episode — that is what stops a device trickling 99 ↔ 100 from re-posting every cooldown.
        var chargingNoticeLatched = false
    }

    private var parts: [String: PartState] = [:]
    /// Which device and source each part key belongs to, so a successful read can tell a device that
    /// went away (D1). Only a device absent from its own source's successful read counts as gone.
    private var partOwners: [String: (deviceID: String, source: DeviceAlertSource)] = [:]
    private var seededSources: Set<DeviceAlertSource> = []

    /// At most one reading per (device, part): a part two components claim is ambiguous and left unread.
    /// The buds fold into one (a repeated Left or Right keeps the last), which takes its percent, label and
    /// charging from the lower present bud (Left on a tie); an unknown label is skipped. A 0 % component is
    /// unread for alerts.
    static func readings(from devices: [DeviceBattery]) -> [DeviceAlertReading] {
        devices.flatMap { device -> [DeviceAlertReading] in
            func reading(_ part: DeviceAlertPart, _ component: DeviceBatteryComponent,
                         charging: Bool?, budLabel: String? = nil) -> DeviceAlertReading {
                DeviceAlertReading(deviceID: device.id, name: device.name, deviceClass: device.deviceClass,
                                   part: part, percent: component.percent, charging: charging,
                                   lowWarnLevel: component.lowWarnLevel, budLabel: budLabel)
            }
            var out: [DeviceAlertReading] = []
            var left: DeviceBatteryComponent?
            var right: DeviceBatteryComponent?
            for component in device.components {
                switch component.label?.lowercased() {
                case nil:     out.append(reading(.single, component, charging: component.charging))
                case "case":  out.append(reading(.caseBattery, component, charging: component.charging))
                case "left":  if component.percent > 0 { left = component }
                case "right": if component.percent > 0 { right = component }
                default:      continue
                }
            }
            let claims = Dictionary(grouping: out, by: \.part)
            out.removeAll { (claims[$0.part]?.count ?? 0) > 1 || $0.percent == 0 }
            let buds = [left.map { ("Left", $0) }, right.map { ("Right", $0) }].compactMap { $0 }
            if let lower = buds.min(by: { $0.1.percent < $1.1.percent }) {
                var r = reading(.buds, lower.1, charging: lower.1.charging, budLabel: lower.0)
                if buds.count == 2 { r.otherBudPercent = buds.first { $0.0 != lower.0 }?.1.percent }
                out.append(r)
            }
            return out
        }
    }

    /// The first call for a source seeds its parts silently. A part missing from `readings` is left as it was.
    /// `settings` filters only what is returned, so turning a switch on later never fires a backlog.
    mutating func observe(_ readings: [DeviceAlertReading], from source: DeviceAlertSource,
                          settings: DeviceAlertSettings) -> [DeviceAlertEvent] {
        let seeding = seededSources.insert(source).inserted
        // D1: a device missing from this source's successful read went away — its charging episode ends.
        // (A device whose every part was unread this time also drops out; the cost is at most one extra
        // charging notice after a later real false → true flip, never a missed low.)
        let present = Set(readings.map(\.deviceID))
        for (key, owner) in partOwners where owner.source == source && !present.contains(owner.deviceID) {
            parts[key]?.chargingNoticeLatched = false
        }
        var events: [DeviceAlertEvent] = []
        for reading in readings {
            let key = "\(reading.deviceID)|\(reading.part.rawValue)"
            partOwners[key] = (reading.deviceID, source)
            var state = parts[key] ?? PartState()
            let level = settings.lowThreshold ?? reading.lowWarnLevel ?? Self.defaultLowLevel
            events += Self.advance(&state, with: Self.namingBothBudsWhenLow(reading, level: level), level: level)
            parts[key] = state
        }
        if seeding { return [] }
        return events.filter { event in
            switch event {
            case .low, .veryLow:      return settings.lowEnabled
            case .charging, .charged: return settings.chargingEnabled
            }
        }
    }

    /// Wave D fix round 1 (review M-3): a buds reading whose other bud is low too names no bud, so the notice
    /// speaks of both.
    private static func namingBothBudsWhenLow(_ reading: DeviceAlertReading, level: Int) -> DeviceAlertReading {
        guard reading.part == .buds, let other = reading.otherBudPercent, isLow(percent: other, level: level) else {
            return reading
        }
        return DeviceAlertReading(deviceID: reading.deviceID, name: reading.name, deviceClass: reading.deviceClass,
                                  part: reading.part, percent: reading.percent, charging: reading.charging,
                                  lowWarnLevel: reading.lowWarnLevel, budLabel: nil,
                                  otherBudPercent: reading.otherBudPercent)
    }

    private static func advance(_ state: inout PartState, with reading: DeviceAlertReading,
                                level: Int) -> [DeviceAlertEvent] {
        var events: [DeviceAlertEvent] = []
        let percent = reading.percent

        if reading.charging == true {
            state.lowLatched = false
            state.veryLowLatched = false
        } else if reading.charging == nil && state.lastKnownCharging == true {
            // An unread charging value is not "not charging": no low notice and no re-arm from this read.
        } else {
            if percent >= level + rearmMargin { state.lowLatched = false }
            if percent >= veryLowLevel + rearmMargin { state.veryLowLatched = false }
            if percent <= veryLowLevel && !state.veryLowLatched {
                state.veryLowLatched = true
                state.lowLatched = true
                events.append(.veryLow(reading))
            } else if percent <= level && level > veryLowLevel && !state.lowLatched {
                state.lowLatched = true
                events.append(.low(reading))
            }
        }

        if percent < chargedRearmBelow { state.chargedLatched = false }
        if let charging = reading.charging {
            if charging {
                // D1: only below 100, and once per episode (see `chargingNoticeLatched`).
                if percent < fullLevel {
                    if state.lastKnownCharging == false && !state.chargingNoticeLatched {
                        events.append(.charging(reading))
                    }
                    state.chargingNoticeLatched = true
                }
                // First seen already full is not an episode, so it never reports "charged".
                if percent < fullLevel { state.chargingEpisode = true }
            } else if percent < fullLevel {
                state.chargingEpisode = false
                state.chargingNoticeLatched = false
            }
            state.lastKnownCharging = charging
        }
        if percent >= fullLevel && state.chargingEpisode && !state.chargedLatched {
            state.chargedLatched = true
            events.append(.charged(reading))
        }
        return events
    }
}
