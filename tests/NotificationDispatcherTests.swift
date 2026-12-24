import XCTest
@testable import Battery

/// Phase 5.6 (S5): the cooldown ledger must reflect ONLY confirmed posts. A dropped post must leave
/// no stamp, so the next genuine occurrence of the kind is not silently muzzled. Tested through the
/// NotificationPresenting seam with a mock that can fail the post, host-app-free.
@MainActor
final class NotificationDispatcherTests: XCTestCase {

    private actor MockPresenter: NotificationPresenting {
        private let succeeds: Bool
        private(set) var postCount = 0
        init(succeeds: Bool) { self.succeeds = succeeds }
        func post(_ plan: NotificationPlan) async -> Bool { postCount += 1; return succeeds }
    }

    private func samplePlan() -> NotificationPlan {
        NotificationDecision.plan(for: .fullyCharged)
    }

    func testFailedPostLeavesNoStamp() async {
        let mock = MockPresenter(succeeds: false)
        let dispatcher = NotificationDispatcher(presenter: mock)
        let stamped = await dispatcher.dispatch(samplePlan(), key: "k", now: Date())
        XCTAssertFalse(stamped)
        XCTAssertNil(dispatcher.lastNotified["k"], "a dropped post must not stamp the cooldown")
        let calls = await mock.postCount
        XCTAssertEqual(calls, 1)
    }

    func testConfirmedPostStamps() async {
        let mock = MockPresenter(succeeds: true)
        let dispatcher = NotificationDispatcher(presenter: mock)
        let when = Date()
        let stamped = await dispatcher.dispatch(samplePlan(), key: "k", now: when)
        XCTAssertTrue(stamped)
        XCTAssertEqual(dispatcher.lastNotified["k"], when, "a confirmed post must stamp the cooldown")
    }

    func testRearmClearsStamp() async {
        let mock = MockPresenter(succeeds: true)
        let dispatcher = NotificationDispatcher(presenter: mock)
        _ = await dispatcher.dispatch(samplePlan(), key: "k", now: Date())
        XCTAssertNotNil(dispatcher.lastNotified["k"])
        dispatcher.rearm("k")
        XCTAssertNil(dispatcher.lastNotified["k"])
    }

    func testBeginRefusesAKeyAlreadyInFlight() async {
        let d = NotificationDispatcher(presenter: MockPresenter(succeeds: true))
        XCTAssertTrue(d.begin("k"))
        XCTAssertFalse(d.begin("k"), "a second emit in the same moment must not post twice")
        await d.dispatch(samplePlan(), key: "k", now: Date())
        XCTAssertTrue(d.begin("k"), "the mark clears once the post finishes")
    }

    func testFailedPostClearsTheInFlightMark() async {
        let d = NotificationDispatcher(presenter: MockPresenter(succeeds: false))
        XCTAssertTrue(d.begin("k"))
        await d.dispatch(samplePlan(), key: "k", now: Date())
        XCTAssertTrue(d.begin("k"), "a dropped post must not leave the key stuck")
    }

    /// The stamp is the once-per-episode latch: it does not age out, only `rearm` clears it.
    func testConfirmedPostStaysLatchedUntilRearm() async {
        let d = NotificationDispatcher(presenter: MockPresenter(succeeds: true))
        XCTAssertFalse(d.isLatched("k"))
        await d.dispatch(samplePlan(), key: "k", now: Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertTrue(d.isLatched("k"), "an old stamp is still latched, whatever the cooldown says")
        d.rearm("k")
        XCTAssertFalse(d.isLatched("k"))
    }

    func testPlanDefaultsKeepSoundAndNoThumbnail() {
        let p = NotificationDecision.plan(for: .lowBattery(15))
        XCTAssertTrue(p.playsSound)
        XCTAssertNil(p.thumbnailSymbol)
    }
}
