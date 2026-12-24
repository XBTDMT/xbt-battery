import Foundation

/// Spec 33: the banner for each device notice. Pure. The wording is the owner's pick (1-B, 2-A, 4-B),
/// so a changed word is a defect.
enum DeviceAlertCopy {

    static func plan(for event: DeviceAlertEvent) -> NotificationPlan {
        let r = event.reading
        var plan = NotificationPlan(identifier: "device.\(r.deviceID).\(r.part.rawValue).\(suffix(for: event))",
                                    title: title(for: event), body: body(for: event),
                                    threadIdentifier: "device.\(r.deviceID)")
        switch event {
        case .low, .veryLow:      plan.playsSound = true
        case .charging, .charged: plan.playsSound = false
        }
        plan.thumbnailSymbol = DeviceIcon.symbol(for: r.deviceClass, name: r.name)
        return plan
    }

    /// Keyed by the plan's identifier, so each device, part and event cools down on its own.
    static func cooldown(for event: DeviceAlertEvent) -> TimeInterval {
        switch event {
        case .low, .veryLow:      return 1800
        case .charging, .charged: return 300
        }
    }

    private static func suffix(for event: DeviceAlertEvent) -> String {
        switch event {
        case .low:      return "low"
        case .veryLow:  return "verylow"
        case .charging: return "charging"
        case .charged:  return "charged"
        }
    }

    private static func title(for event: DeviceAlertEvent) -> String {
        let r = event.reading
        // The case and the pair of buds read the same way whatever the device class is.
        let subject = r.part == .caseBattery ? "\(r.name) case" : r.name
        let verb: String
        switch r.part {
        case .single:      verb = isPlural(r.deviceClass) ? "are" : "is"
        case .buds:        verb = "are"
        case .caseBattery: verb = "is"
        }
        switch event {
        case .low:      return r.part == .caseBattery ? "\(subject) is low" : "\(subject) battery low"
        case .veryLow:  return r.part == .caseBattery ? "\(subject) is very low" : "\(subject) battery very low"
        case .charging: return "\(subject) \(verb) charging"
        case .charged:  return "\(subject) \(verb) fully charged"
        }
    }

    private static func body(for event: DeviceAlertEvent) -> String {
        let r = event.reading
        let veryLow: Bool
        switch event {
        case .low:      veryLow = false
        case .veryLow:  veryLow = true
        case .charging: return "\(r.percent)% now"
        case .charged:  return "100% — ready to use"
        }
        let when = veryLow ? "now" : "soon"
        switch r.part {
        case .single:
            return "\(r.percent)% — charge \(isPlural(r.deviceClass) ? "them" : "it") \(when)"
        case .caseBattery:
            return "\(r.percent)% — charge the case \(when)"
        case .buds:
            // Wave D (ruled by the owner 2026-12-24): "it" for the one bud named, "them" only for both — the rules name
            // no bud when both are low (`DeviceAlertRules.namingBothBudsWhenLow`).
            let who = r.budLabel.map { "\($0) bud is" } ?? "Buds are"
            let them = r.budLabel == nil ? "them" : "it"
            return "\(who) \(veryLow ? "very low" : "low") — put \(them) in the case"
        }
    }

    private static func isPlural(_ deviceClass: DeviceClass) -> Bool {
        switch deviceClass {
        case .airpods, .airpodsMax, .headphones:                                return true
        case .mouse, .keyboard, .trackpad, .applewatch, .iphone, .generic:      return false
        }
    }
}

private extension DeviceAlertEvent {
    var reading: DeviceAlertReading {
        switch self {
        case .low(let r), .veryLow(let r), .charging(let r), .charged(let r): return r
        }
    }
}
