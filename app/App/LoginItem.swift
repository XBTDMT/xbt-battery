import Foundation
import ServiceManagement
import os   // OSAllocatedUnfairLock (the write gate)

/// #27 (4.E sec 4): launch-at-login via `SMAppService.mainApp`, behind a popover toggle (default
/// OFF). The service is SEAMED so the model's toggle/status logic unit-tests without touching real
/// Login Items. Status is reflected HONESTLY — including `.requiresApproval` (the user enabled it
/// but must approve in System Settings → Login Items).

enum LoginStatus: Equatable {
    case enabled          // launches at login
    case notRegistered    // off (the default)
    case requiresApproval // registered but awaiting the user's approval in System Settings
    case notFound         // the service isn't installed/visible
    case unknown
}

protocol LoginItemServicing: AnyObject {
    var status: LoginStatus { get }
    func register() throws
    func unregister() throws
}

/// Live `SMAppService.mainApp` wrapper.
final class LiveLoginItemService: LoginItemServicing {
    private let service = SMAppService.mainApp
    var status: LoginStatus {
        switch service.status {
        case .enabled:         return .enabled
        case .notRegistered:   return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound:        return .notFound
        @unknown default:      return .unknown
        }
    }
    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}

/// Wave E (VM live test 2026-12-24, F11; fix round 1, review I-3): once uninstall's "Remove app preferences & data"
/// has run, NO preference is written again this session. Every app store writes through `AppDefaults.shared`, so the
/// gate is ONE switch, not a check in each writer: on the VM the Settings window wrote `loginItem.suggestionShown.v1`
/// back at once, and on a laptop the Energy / Devices tabs write `adapter.last.v1` on every visit.
///
/// A `UserDefaults` over the app's own domain (`suiteName: nil` is the standard search list) whose writes are dropped
/// once `closeWrites()` has run. Reads pass through untouched. Removing a key writes no value, so it is not gated.
final class GatedUserDefaults: UserDefaults, @unchecked Sendable {
    private let closed = OSAllocatedUnfairLock(initialState: false)

    var isClosed: Bool { closed.withLock { $0 } }
    /// One-way for the rest of the process.
    func closeWrites() { closed.withLock { $0 = true } }

    override func set(_ value: Any?, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Int, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Float, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Double, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(value, forKey: defaultName)
    }
    override func set(_ value: Bool, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(value, forKey: defaultName)
    }
    override func set(_ url: URL?, forKey defaultName: String) {
        guard !isClosed else { return }
        super.set(url, forKey: defaultName)
    }
    override func setValue(_ value: Any?, forKey key: String) {
        guard !isClosed else { return }
        super.setValue(value, forKey: key)
    }
}

/// The app's preferences: the ONE `UserDefaults` every production store is given (its default argument), and
/// `@AppStorage` through `store:`. The uninstall residue step (`LiveAppResidueRemoving.removeAppResidue`) closes it
/// FIRST, then removes the domain and the data folder, so no write can land in between.
enum AppDefaults {
    /// `nonisolated(unsafe)`: this SDK marks `UserDefaults` non-Sendable, though Apple documents it thread-safe; the
    /// gate's own flag is behind a lock, and the reference itself is never reassigned.
    nonisolated(unsafe) static let shared: GatedUserDefaults = GatedUserDefaults(suiteName: nil)!
}

@MainActor
final class LoginItemModel: ObservableObject {
    @Published private(set) var status: LoginStatus
    @Published private(set) var lastError: String?

    private let service: any LoginItemServicing
    private let defaults: UserDefaults
    private static let suggestionKey = "loginItem.suggestionShown.v1"

    init(service: any LoginItemServicing = LiveLoginItemService(), defaults: UserDefaults = AppDefaults.shared) {
        self.service = service
        self.defaults = defaults
        self.status = service.status
    }

    /// Registered-and-approved. The toggle treats `.requiresApproval` as ON-but-pending (the user
    /// asked for it); the section surfaces the approval path separately.
    var isOn: Bool { status == .enabled || status == .requiresApproval }
    var needsApproval: Bool { status == .requiresApproval }

    /// Wave E, F11: reads as shown once the prefs are removed (the gate is closed), so the suggestion does not come
    /// back on an app that is being uninstalled. The write itself is dropped by the gate.
    var suggestionShown: Bool {
        (defaults as? GatedUserDefaults)?.isClosed == true || defaults.bool(forKey: Self.suggestionKey)
    }
    func markSuggestionShown() { defaults.set(true, forKey: Self.suggestionKey) }

    func refresh() { status = service.status }

    /// Toggle target: register on, unregister off; reflect the resulting real status. Never throws
    /// to the UI — errors surface as `lastError`.
    func setEnabled(_ on: Bool) {
        do {
            if on { try service.register() } else { try service.unregister() }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
    }
}
