import XCTest
@testable import Battery

/// Spec 33 §4: the coordinator runs the rules on every successful read and posts only with the master
/// switch on, once per crossing, behind the dispatcher's cooldown.
@MainActor
final class DeviceAlertCoordinatorTests: XCTestCase {

    private actor MockPresenter: NotificationPresenting {
        private(set) var titles: [String] = []
        func post(_ plan: NotificationPlan) async -> Bool { titles.append(plan.title); return true }
    }

    private final class Clock { var t = Date(timeIntervalSinceReferenceDate: 0) }

    private var suite = ""
    private var store: NotificationPreferencesStore!
    private var presenter: MockPresenter!
    private var clock: Clock!
    private var coordinator: DeviceAlertCoordinator!

    private func make(master: Bool) {
        suite = "test.devicealerts.\(UUID().uuidString)"
        store = NotificationPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        store.masterEnabled = master
        presenter = MockPresenter()
        clock = Clock()
        let clock = self.clock!
        coordinator = DeviceAlertCoordinator(store: store, presenter: presenter, now: { clock.t })
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    /// One successful read of one AirPods Max, then the post it started (if any).
    private func observe(_ percent: Int, charging: Bool? = false) async {
        coordinator.observe([DeviceAlertReading(deviceID: "A", name: "AirPods Max", deviceClass: .airpodsMax,
                                                part: .single, percent: percent, charging: charging,
                                                lowWarnLevel: nil, budLabel: nil)],
                            from: .accessories)
        await coordinator.posting?.value
    }

    private func titles() async -> [String] { await presenter.titles }

    func testMasterOffPostsNothingButLatches() async {
        make(master: false)
        await observe(25)
        await observe(19)
        var posted = await titles()
        XCTAssertEqual(posted, [])
        store.masterEnabled = true
        await observe(18)
        posted = await titles()
        XCTAssertEqual(posted, [], "the crossing was latched while the master switch was off")
    }

    func testLowPostsOncePerCrossing() async {
        make(master: true)
        await observe(25)
        await observe(19)
        await observe(18)
        let posted = await titles()
        XCTAssertEqual(posted, ["AirPods Max battery low"])
    }

    func testChargingOffByDefault() async {
        make(master: true)
        await observe(50, charging: false)
        await observe(50, charging: true)
        let posted = await titles()
        XCTAssertEqual(posted, [])
    }

    /// A second crossing inside the cooldown is dropped, and the drop must not leave the key in flight.
    func testCooldownHoldsASecondCrossingAndThenReleases() async {
        make(master: true)
        await observe(25)
        await observe(19)
        clock.t = Date(timeIntervalSinceReferenceDate: 1799)
        await observe(30)
        await observe(19)
        var posted = await titles()
        XCTAssertEqual(posted.count, 1)
        clock.t = Date(timeIntervalSinceReferenceDate: 1800)
        await observe(30)
        await observe(19)
        posted = await titles()
        XCTAssertEqual(posted.count, 2)
    }
    /// QA round 1, T4: a clock set back by hours does not hold the next crossing for those hours.
    func testAClockSetBackDoesNotHoldTheCooldown() async {
        make(master: true)
        clock.t = Date(timeIntervalSinceReferenceDate: 10_000)
        await observe(25)
        await observe(19)
        clock.t = Date(timeIntervalSinceReferenceDate: 0)   // back 10 000 s
        await observe(30)
        await observe(19)
        let posted = await titles()
        XCTAssertEqual(posted.count, 2)
    }
}
