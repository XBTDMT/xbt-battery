import XCTest
@testable import Battery

/// Sprint 4.4: the UserDefaults-backed preferences store. Default-OFF is the natural unset-bool
/// value; default-ON keys read true via an explicit fallback (matching the codebase's
/// "hardcode defaults in the initializer" convention — no register(defaults:) global side effects).
@MainActor
final class NotificationPreferencesStoreTests: XCTestCase {

    /// A throwaway suite so tests never touch the real .standard domain.
    private func freshStore() -> (NotificationPreferencesStore, UserDefaults, String) {
        let name = "test.notifications.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (NotificationPreferencesStore(defaults: defaults), defaults, name)
    }

    func testFreshStoreReadsSpecDefaults() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(store.prefs, NotificationPrefs.defaults)
        XCTAssertFalse(store.masterEnabled)            // sec 1: master default OFF
    }

    func testMasterTogglePersistsAcrossInstances() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        store.masterEnabled = true
        let reloaded = NotificationPreferencesStore(defaults: defaults)
        XCTAssertTrue(reloaded.masterEnabled)
        XCTAssertTrue(reloaded.prefs.masterEnabled)
    }

    func testPerEventTogglePersists() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        store.setEnabled(false, for: .fullyCharged)    // flip a default-ON event off
        store.setEnabled(true, for: .limitReached)     // flip a default-OFF event on
        let reloaded = NotificationPreferencesStore(defaults: defaults)
        XCTAssertFalse(reloaded.prefs.fullyCharged)
        XCTAssertTrue(reloaded.prefs.limitReached)
    }

    func testTogglingOneEventLeavesOthersAtDefault() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        store.setEnabled(false, for: .setupProblem)
        let p = store.prefs
        XCTAssertFalse(p.setupProblem)                 // changed
        XCTAssertTrue(p.fullyCharged)                  // untouched default-ON
        XCTAssertTrue(p.topUpComplete)
        XCTAssertTrue(p.scheduledApplied)
        XCTAssertFalse(p.lowBattery)                   // untouched default-OFF
        XCTAssertFalse(p.limitReached)
    }

    func testIsEnabledReflectsStoredState() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(store.isEnabled(.topUpComplete))   // default ON
        store.setEnabled(false, for: .topUpComplete)
        XCTAssertFalse(store.isEnabled(.topUpComplete))
    }

    func testLowBatteryThresholdDefaultsToTwentyAndPersists() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(store.prefs.lowBatteryThreshold, 20, "fresh store defaults the threshold to 20")
        store.lowBatteryThreshold = 15
        let reloaded = NotificationPreferencesStore(defaults: defaults)
        XCTAssertEqual(reloaded.lowBatteryThreshold, 15, "a written threshold persists across instances")
        XCTAssertEqual(reloaded.prefs.lowBatteryThreshold, 15)
    }

    // MARK: - Device alert preferences (spec 33 §5)

    func testDeviceDefaults() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(store.deviceLowEnabled)
        XCTAssertFalse(store.deviceChargingEnabled)
        XCTAssertNil(store.deviceLowThreshold)
        XCTAssertFalse(store.razerEnabled)
    }

    func testDeviceTogglesPersistUnderTheirKeys() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        store.deviceLowEnabled = false
        store.deviceChargingEnabled = true
        store.razerEnabled = true
        let reloaded = NotificationPreferencesStore(defaults: defaults)
        XCTAssertFalse(reloaded.deviceLowEnabled)
        XCTAssertTrue(reloaded.deviceChargingEnabled)
        XCTAssertTrue(reloaded.razerEnabled)
        XCTAssertEqual(defaults.object(forKey: "notifications.device.low.v1") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "notifications.device.charging.v1") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "notifications.device.razer.v1") as? Bool, true)
    }

    func testDeviceThresholdRoundTripsAndClears() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        store.deviceLowThreshold = 15
        XCTAssertEqual(store.deviceLowThreshold, 15)
        XCTAssertEqual(defaults.object(forKey: "notifications.device.lowThreshold.v1") as? Int, 15)
        store.deviceLowThreshold = nil
        XCTAssertNil(store.deviceLowThreshold)
        XCTAssertNil(defaults.object(forKey: "notifications.device.lowThreshold.v1"))
    }

    func testWrongTypedDeviceKeysReadAsDefaults() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("yes", forKey: "notifications.device.low.v1")
        defaults.set("yes", forKey: "notifications.device.charging.v1")
        defaults.set("x", forKey: "notifications.device.lowThreshold.v1")
        defaults.set("yes", forKey: "notifications.device.razer.v1")
        XCTAssertTrue(store.deviceLowEnabled)
        XCTAssertFalse(store.deviceChargingEnabled)
        XCTAssertNil(store.deviceLowThreshold)
        XCTAssertFalse(store.razerEnabled)
    }

    func testDeviceAlertSettingsAssemblesTheStoredValues() {
        let (store, defaults, name) = freshStore()
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(store.deviceAlertSettings,
                       DeviceAlertSettings(lowEnabled: true, chargingEnabled: false, lowThreshold: nil))
        store.deviceLowEnabled = false
        store.deviceChargingEnabled = true
        store.deviceLowThreshold = 15
        XCTAssertEqual(store.deviceAlertSettings,
                       DeviceAlertSettings(lowEnabled: false, chargingEnabled: true, lowThreshold: 15))
    }
}
