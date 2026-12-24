import Foundation

/// Phase 5.6 (S5): owns the notification cooldown ledger and the post-then-stamp sequencing,
/// extracted from NotificationCoordinator so the "stamp a cooldown ONLY after a confirmed post"
/// invariant is testable host-app-free. emit() reads `lastNotified` for the pure shouldNotify
/// decision, then hands the survivor here to post and conditionally stamp.
@MainActor
final class NotificationDispatcher {

    private let presenter: any NotificationPresenting
    private(set) var lastNotified: [String: Date] = [:]
    /// Keys whose post has been started and not yet finished.
    private var inFlight: Set<String> = []

    init(presenter: any NotificationPresenting) {
        self.presenter = presenter
    }

    /// Claim `key` before starting a post. False when a post for it is already in flight: the stamp
    /// lands only after the post, so without this two emits in the same moment both get through.
    func begin(_ key: String) -> Bool {
        inFlight.insert(key).inserted
    }

    /// Post the plan; stamp the cooldown under `key` ONLY if the post is confirmed. A dropped post
    /// leaves no stamp, so the next genuine occurrence of the kind is not muzzled. Returns whether it
    /// stamped.
    @discardableResult
    func dispatch(_ plan: NotificationPlan, key: String, now: Date) async -> Bool {
        defer { inFlight.remove(key) }
        let posted = await presenter.post(plan)
        if posted { lastNotified[key] = now }
        return posted
    }

    /// Whether a confirmed post under `key` has not been re-armed since. For the once-per-episode
    /// kinds this is the latch: unlike a cooldown it does not age out.
    func isLatched(_ key: String) -> Bool {
        lastNotified[key] != nil
    }

    /// Clear a session latch so the kind can fire again next time its condition rises.
    func rearm(_ key: String) {
        lastNotified[key] = nil
    }
}
