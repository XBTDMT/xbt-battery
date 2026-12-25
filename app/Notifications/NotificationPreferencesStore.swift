import Foundation

/// Sprint 4.4: UserDefaults-backed notification preferences. Keys follow the project convention
/// (`notifications.*.v1`, dot-separated, versioned — like `loginItem.suggestionShown.v1`). Defaults
/// are read with an explicit per-key fallback sourced from `NotificationPrefs.defaults` (the single
/// source of truth), matching the codebase's "hardcode defaults in the initializer" pattern rather
/// than `register(defaults:)` (which mutates a process-global registration domain). `UserDefaults`
/// is injected so the store is testable host-app-free against a throwaway suite.
@MainActor
final class NotificationPreferencesStore {

    private let defaults: UserDefaults

    private static let masterKey = "notifications.master.v1"
    private static func key(for type: NotificationEventType) -> String {
        "notifications.event.\(type.rawValue).v1"
    }
    private static let lowBatteryThresholdKey = "notifications.lowBatteryThreshold.v1"
    private static let deviceLowKey = "notifications.device.low.v1"
    private static let deviceChargingKey = "notifications.device.charging.v1"
    private static let deviceLowThresholdKey = "notifications.device.lowThreshold.v1"
    private static let razerKey = "notifications.device.razer.v1"

    init(defaults: UserDefaults = AppDefaults.shared) {
        self.defaults = defaults
    }

    /// Read with the SPEC default as the fallback when the key has never been written.
    private func bool(_ key: String, default def: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? def : defaults.bool(forKey: key)
    }

    private func int(_ key: String, default def: Int) -> Int {
        defaults.object(forKey: key) == nil ? def : defaults.integer(forKey: key)
    }

    var masterEnabled: Bool {
        get { bool(Self.masterKey, default: NotificationPrefs.defaults.masterEnabled) }
        set { defaults.set(newValue, forKey: Self.masterKey) }
    }

    /// The configurable low-battery warning threshold (percent), SPEC default (20) as the fallback.
    var lowBatteryThreshold: Int {
        get { int(Self.lowBatteryThresholdKey, default: NotificationPrefs.defaults.lowBatteryThreshold) }
        set { defaults.set(newValue, forKey: Self.lowBatteryThresholdKey) }
    }

    /// The current per-event toggle, with the SPEC default as the fallback for an unwritten key.
    func isEnabled(_ type: NotificationEventType) -> Bool {
        bool(Self.key(for: type), default: NotificationPrefs.defaults.isEnabled(type))
    }

    func setEnabled(_ on: Bool, for type: NotificationEventType) {
        defaults.set(on, forKey: Self.key(for: type))
    }

    // MARK: Device alerts (spec 33 §5). Read with `as?`, so a wrong type reads as the default.

    var deviceLowEnabled: Bool {
        get { defaults.object(forKey: Self.deviceLowKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.deviceLowKey) }
    }

    var deviceChargingEnabled: Bool {
        get { defaults.object(forKey: Self.deviceChargingKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Self.deviceChargingKey) }
    }

    /// nil means each device's own level; setting nil removes the key.
    var deviceLowThreshold: Int? {
        get { defaults.object(forKey: Self.deviceLowThresholdKey) as? Int }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.deviceLowThresholdKey)
            } else {
                defaults.removeObject(forKey: Self.deviceLowThresholdKey)
            }
        }
    }

    /// Opt-in Razer mouse reading.
    var razerEnabled: Bool {
        get { defaults.object(forKey: Self.razerKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Self.razerKey) }
    }

    var deviceAlertSettings: DeviceAlertSettings {
        DeviceAlertSettings(
            lowEnabled: deviceLowEnabled,
            chargingEnabled: deviceChargingEnabled,
            lowThreshold: deviceLowThreshold)
    }

    /// The full snapshot the pure decision layer consumes.
    var prefs: NotificationPrefs {
        NotificationPrefs(
            masterEnabled: masterEnabled,
            fullyCharged: isEnabled(.fullyCharged),
            limitReached: isEnabled(.limitReached),
            topUpComplete: isEnabled(.topUpComplete),
            scheduledApplied: isEnabled(.scheduledApplied),
            lowBattery: isEnabled(.lowBattery),
            setupProblem: isEnabled(.setupProblem),
            hotBattery: isEnabled(.hotBattery),
            lowBatteryThreshold: lowBatteryThreshold)
    }
}
