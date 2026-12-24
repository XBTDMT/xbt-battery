import Foundation

/// Spec 33 §4: device readings → the per-device latch → banners. The rules run on every report, so the
/// latches stay true while the master switch is off and turning it on fires no backlog.
@MainActor
final class DeviceAlertCoordinator {

    private var rules = DeviceAlertRules()
    private let store: NotificationPreferencesStore
    private let dispatcher: NotificationDispatcher
    private let now: () -> Date
    /// The posts started by the latest report that had any. For tests to await.
    private(set) var posting: Task<Void, Never>?

    init(store: NotificationPreferencesStore, presenter: any NotificationPresenting,
         now: @escaping () -> Date = { Date() }) {
        self.store = store
        self.dispatcher = NotificationDispatcher(presenter: presenter)
        self.now = now
    }

    func observe(_ readings: [DeviceAlertReading], from source: DeviceAlertSource) {
        let events = rules.observe(readings, from: source, settings: store.deviceAlertSettings)
        guard store.masterEnabled else { return }
        let at = now()
        // The cooldown is checked BEFORE `begin`: only `dispatch` releases a claimed key.
        let plans = events.compactMap { event -> NotificationPlan? in
            let plan = DeviceAlertCopy.plan(for: event)
            if let last = dispatcher.lastNotified[plan.identifier],
               abs(at.timeIntervalSince(last)) < DeviceAlertCopy.cooldown(for: event) { return nil }   // abs: QA round 1, T4
            return dispatcher.begin(plan.identifier) ? plan : nil
        }
        guard !plans.isEmpty else { return }
        posting = Task { [dispatcher] in
            for plan in plans { await dispatcher.dispatch(plan, key: plan.identifier, now: at) }
        }
    }
}
