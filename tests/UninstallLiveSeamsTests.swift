import XCTest
import Shared

/// QA round 1, U1 + U4: the live uninstall seams (app/ChargeControl/UninstallLiveSeams.swift), driven
/// over the real engine / controller with an injected sleep, so no test burns wall-clock.
@MainActor
final class UninstallLiveSeamsTests: XCTestCase {

    /// Counts sleeps and runs `onSleep(n)` (1-based) on each, so a test can clear a busy flag mid-wait.
    @MainActor final class SleepProbe {
        private(set) var count = 0
        var onSleep: (Int) -> Void = { _ in }
        var sleep: UninstallSleep {
            { [self] _ in count += 1; onSleep(count) }
        }
    }

    // MARK: - LiveLimitRestoring.currentLimit

    private func makeEngine(_ scripted: [MockShortcutRunner.Scripted]) -> ChargeLimitEngine {
        ChargeLimitEngine(runner: MockShortcutRunner(scripted), captureStore: MockPauseCaptureStore(),
                          custodyStore: MockLastSetCustodyStore(),
                          clock: MockMonotonicClock(box: MockClockBox(0)))
    }

    func testCurrentLimitIsNilWhenTheReadFailsAfterAGoodWrite() async {
        let engine = makeEngine([
            .init(.success(stdout: "")),                  // Set 100
            .init(.success(stdout: ""), file: "100"),     // read-verify → match
            .init(.automationBlocked(stderrTail: "")),    // the re-read fails
        ])
        let seam = LiveLimitRestoring(engine: engine, setupState: { .ready })
        let outcome = await seam.restoreFullLimit()
        XCTAssertTrue(outcome.didWrite, "precondition: the write landed")
        XCTAssertEqual(engine.lastSetCustody?.value, 100, "precondition: custody holds our own 100")

        let reading = await seam.currentLimit()
        XCTAssertNil(reading, "a failed read is unknown, not the remembered 100")
        XCTAssertEqual(engine.limit, .known(100), "the engine still shows custody — which is why the seam checks syncProblem")
    }

    func testCurrentLimitReturnsAGoodRead() async {
        let engine = makeEngine([
            .init(.success(stdout: "")),
            .init(.success(stdout: ""), file: "100"),
            .init(.success(stdout: ""), file: "80"),      // something lowered it
        ])
        let seam = LiveLimitRestoring(engine: engine, setupState: { .ready })
        _ = await seam.restoreFullLimit()
        let reading = await seam.currentLimit()
        XCTAssertEqual(reading, 80)
    }

    func testRestoreIsUnneededReadsTheEngineAndSetup() async {
        let fresh = makeEngine([])
        XCTAssertTrue(LiveLimitRestoring(engine: fresh, setupState: { .missing(["Battery Limit 80"]) }).restoreIsUnneeded())
        XCTAssertFalse(LiveLimitRestoring(engine: fresh, setupState: { .readyDegraded }).restoreIsUnneeded())

        let written = makeEngine([.init(.success(stdout: "")), .init(.success(stdout: ""), file: "80")])
        _ = await written.userSetLimit(80)
        XCTAssertTrue(LiveLimitRestoring(engine: fresh, setupState: { .unknown }).custodyStillAbsent())
        XCTAssertFalse(LiveLimitRestoring(engine: written, setupState: { .unknown }).custodyStillAbsent())
        XCTAssertFalse(LiveLimitRestoring(engine: written, setupState: { .missing(["Battery Limit 80"]) }).restoreIsUnneeded(),
                       "the app wrote a limit: it must be restored")
    }

    // MARK: - LiveAutomationQuiescing

    final class MockAutomation: AutomationSuspendable {
        private(set) var calls: [String] = []
        let name: String
        init(_ name: String) { self.name = name }
        func suspendAutomation() { calls.append("suspend.\(name)") }
        func resumeAutomation() { calls.append("resume.\(name)") }
    }

    func testQuiesceReturnsOnceTheEngineIsIdle() async {
        let probe = SleepProbe()
        var busy = true
        probe.onSleep = { n in if n == 3 { busy = false } }
        let parts = [MockAutomation("schedule"), MockAutomation("topUp"), MockAutomation("autoEnergy")]
        let q = LiveAutomationQuiescing(automation: parts, autoEnergySetInFlight: { false },
                                        commandInFlight: { busy }, sleep: probe.sleep)
        await q.quiesce()
        XCTAssertEqual(probe.count, 3, "it waits exactly until the command clears, no longer")
        XCTAssertEqual(parts.flatMap(\.calls), ["suspend.schedule", "suspend.topUp", "suspend.autoEnergy"])
        q.resume()
        XCTAssertEqual(parts.flatMap(\.calls).filter { $0.hasPrefix("resume") },
                       ["resume.schedule", "resume.topUp", "resume.autoEnergy"])
    }

    func testQuiesceGivesUpAtItsCaps() async {
        let probe = SleepProbe()
        let q = LiveAutomationQuiescing(automation: [], autoEnergySetInFlight: { true },
                                        commandInFlight: { true }, sleep: probe.sleep)
        await q.quiesce()
        XCTAssertEqual(probe.count, LiveAutomationQuiescing.autoEnergyWait.maxSpins
                                    + LiveAutomationQuiescing.commandWait.maxSpins)
        XCTAssertEqual(LiveAutomationQuiescing.autoEnergyWait.maxSpins, 20)
        XCTAssertEqual(LiveAutomationQuiescing.commandWait.maxSpins, 180)
    }

    // MARK: - LiveEnergyRestoring (U4)

    /// Holds each completion until the test fires it; once `replyAtOnce` is set, later calls succeed at once.
    final class HoldingSetter: EnergyModeSetter {
        private(set) var calls: [(mode: Int, source: Int)] = []
        var held: [@Sendable (Result<String, HelperClientError>) -> Void] = []
        var replyAtOnce = false
        func setEnergyMode(mode: Int, source: Int,
                           completion: @escaping @Sendable (Result<String, HelperClientError>) -> Void) {
            calls.append((mode, source))
            if replyAtOnce { completion(.success("\(mode)")) } else { held.append(completion) }
        }
    }

    func testEnergyRestoreWaitsOutASetAlreadyInFlight() async {
        let setter = HoldingSetter()
        let controller = EnergyModeController(setter: setter, scheduleWatchdog: { _, _ in })
        controller.setMode(EnergyModeValue.low.rawValue, source: EnergySource.battery.rawValue)
        XCTAssertTrue(controller.isBusy, "precondition: an auto set is in flight")

        let probe = SleepProbe()
        probe.onSleep = { n in
            guard n == 2 else { return }
            setter.replyAtOnce = true
            setter.held.removeFirst()(.success("1"))   // the in-flight set settles mid-wait
        }
        let seam = LiveEnergyRestoring(controller: controller, sleep: probe.sleep)
        let ok = await seam.restoreAutomatic()
        XCTAssertTrue(ok, "the restore runs after the in-flight set, instead of being dropped")
        XCTAssertEqual(probe.count, 2)
        XCTAssertEqual(setter.calls.map(\.mode), [EnergyModeValue.low.rawValue, EnergyModeValue.automatic.rawValue])
        XCTAssertEqual(setter.calls.last?.source, EnergySource.all.rawValue)
    }

    func testEnergyRestoreGivesUpAtItsCap() async {
        let setter = HoldingSetter()
        let controller = EnergyModeController(setter: setter, scheduleWatchdog: { _, _ in })
        controller.setMode(EnergyModeValue.low.rawValue, source: EnergySource.battery.rawValue)
        let probe = SleepProbe()
        let seam = LiveEnergyRestoring(controller: controller, sleep: probe.sleep)
        let ok = await seam.restoreAutomatic()
        XCTAssertFalse(ok, "still busy at the cap: the controller drops the set, an honest failure")
        XCTAssertEqual(probe.count, LiveEnergyRestoring.busyWait.maxSpins)
        XCTAssertEqual(setter.calls.count, 1, "the dropped restore never reached the helper")
    }

    func testEnergyRestoreDoesNotWaitWhenIdle() async {
        let setter = HoldingSetter()
        setter.replyAtOnce = true
        let controller = EnergyModeController(setter: setter, scheduleWatchdog: { _, _ in })
        let probe = SleepProbe()
        let ok = await LiveEnergyRestoring(controller: controller, sleep: probe.sleep).restoreAutomatic()
        XCTAssertTrue(ok)
        XCTAssertEqual(probe.count, 0)
    }
}
