import XCTest
import Shared   // BatteryAppIDs (wave E, F10)

/// 5.5 Cut 2 — the ordered uninstall teardown. These are ORDERING proofs: the three restores
/// (limit → energy → schedule) MUST all succeed, in order, BEFORE anything is unregistered; any
/// failure in steps 1–3 aborts the remainder with nothing torn down; steps 4–6 are best-effort
/// teardown that record per-step status but never abort. Mock seams record a single global call
/// order so "ran / did-not-run / in-what-order" is directly assertable.
@MainActor
final class UninstallCoordinatorTests: XCTestCase {

    // MARK: shared ordered call log (only ever touched on the main actor during a run)

    final class OrderLog {
        private(set) var calls: [String] = []
        func record(_ s: String) { calls.append(s) }
    }

    // MARK: the four new seams (all @MainActor — they wrap @MainActor engines)

    final class MockSeams: LimitRestoring, EnergyRestoring, ScheduleClearing, AppResidueRemoving,
        AutomationQuiescing, HelperPreflighting {
        let log: OrderLog
        var limitOutcomes: [CommandOutcome]   // popped per restoreFullLimit call (default → .applied)
        var energyOK: Bool
        var scheduleOK: Bool
        var limitReading: Int? = 100          // what the pre-unregister re-read returns
        var restoreUnneeded = false           // U3: never set + setup known missing (a query, not logged)
        var helperAnswersValue = true         // U2: the preflight round trip
        var restoreUnneededAfterFirstAsk: Bool?   // F2: the setup state moves mid-run
        var custodyAbsent = true                  // F2: false = a Set landed since step 1
        init(log: OrderLog, limitOutcomes: [CommandOutcome] = [.applied],
             energyOK: Bool = true, scheduleOK: Bool = true) {
            self.log = log; self.limitOutcomes = limitOutcomes
            self.energyOK = energyOK; self.scheduleOK = scheduleOK
        }
        func restoreFullLimit() async -> CommandOutcome {
            log.record("limit")
            return limitOutcomes.isEmpty ? .applied : limitOutcomes.removeFirst()
        }
        func waitUntilIdle() async { log.record("waitIdle") }
        func currentLimit() async -> Int? { log.record("readLimit"); return limitReading }
        func restoreAutomatic() async -> Bool { log.record("energy"); return energyOK }
        func clearRepeatingSchedule() async -> Bool { log.record("schedule"); return scheduleOK }
        func removeAppResidue() { log.record("residue") }
        func quiesce() async { log.record("quiesce") }
        func resume() { log.record("resume") }
        func restoreIsUnneeded() -> Bool {
            defer { if let next = restoreUnneededAfterFirstAsk { restoreUnneeded = next } }
            return restoreUnneeded
        }
        func custodyStillAbsent() -> Bool { custodyAbsent }
        func helperAnswers() async -> Bool { log.record("preflight"); return helperAnswersValue }
    }

    // MARK: the two reused existing seams (nonisolated protocols → plain mocks)

    final class MockDaemon: DaemonService {
        let log: OrderLog; let label: String; var error: Error?
        var statusValue: DaemonServiceStatus = .enabled
        init(log: OrderLog, label: String, error: Error? = nil) {
            self.log = log; self.label = label; self.error = error
        }
        func register() throws {}
        func unregister() throws { log.record(label); if let error { throw error } }
    }

    final class MockLogin: LoginItemServicing {
        let log: OrderLog; var status: LoginStatus; var error: Error?
        init(log: OrderLog, status: LoginStatus = .notRegistered, error: Error? = nil) {
            self.log = log; self.status = status; self.error = error
        }
        func register() throws {}
        func unregister() throws { log.record("login"); if let error { throw error }; status = .notRegistered }
    }

    // MARK: factory

    private func makeCoordinator(
        limitOutcomes: [CommandOutcome] = [.applied],
        energyOK: Bool = true,
        scheduleOK: Bool = true,
        primaryDaemonError: Error? = nil,
        legacyDaemonError: Error? = nil,
        loginError: Error? = nil,
        limitReading: Int? = 100,
        helperStatus: DaemonServiceStatus = .enabled,
        helperAnswers: Bool = true,
        restoreUnneeded: Bool = false,
        restoreUnneededAfterFirstAsk: Bool? = nil,
        custodyAbsent: Bool = true,
        loginStatus: LoginStatus = .enabled,
        helperState: HelperUIState? = nil,
        noBattery: Bool = false
    ) -> (UninstallCoordinator, OrderLog) {
        let (coord, log, _, _) = makeCoordinatorAndSeams(
            limitOutcomes: limitOutcomes, energyOK: energyOK, scheduleOK: scheduleOK,
            primaryDaemonError: primaryDaemonError, legacyDaemonError: legacyDaemonError, loginError: loginError,
            limitReading: limitReading, helperStatus: helperStatus, helperAnswers: helperAnswers,
            restoreUnneeded: restoreUnneeded, restoreUnneededAfterFirstAsk: restoreUnneededAfterFirstAsk,
            custodyAbsent: custodyAbsent, loginStatus: loginStatus, helperState: helperState, noBattery: noBattery)
        return (coord, log)
    }

    /// The same factory, also handing back the seams and the primary daemon so a test can change the world
    /// between two clicks (wave D fix round: the helper approved after the preflight stop).
    private func makeCoordinatorAndSeams(
        limitOutcomes: [CommandOutcome] = [.applied],
        energyOK: Bool = true,
        scheduleOK: Bool = true,
        primaryDaemonError: Error? = nil,
        legacyDaemonError: Error? = nil,
        loginError: Error? = nil,
        limitReading: Int? = 100,
        helperStatus: DaemonServiceStatus = .enabled,
        helperAnswers: Bool = true,
        restoreUnneeded: Bool = false,
        restoreUnneededAfterFirstAsk: Bool? = nil,
        custodyAbsent: Bool = true,
        loginStatus: LoginStatus = .enabled,   // wave E: a login item that is on, so step 5 has one to remove
        helperState: HelperUIState? = nil,
        noBattery: Bool = false
    ) -> (UninstallCoordinator, OrderLog, MockSeams, MockDaemon) {
        let log = OrderLog()
        let seams = MockSeams(log: log, limitOutcomes: limitOutcomes, energyOK: energyOK, scheduleOK: scheduleOK)
        seams.limitReading = limitReading
        seams.helperAnswersValue = helperAnswers
        seams.restoreUnneeded = restoreUnneeded
        seams.restoreUnneededAfterFirstAsk = restoreUnneededAfterFirstAsk
        seams.custodyAbsent = custodyAbsent
        let primary = MockDaemon(log: log, label: "daemon.primary", error: primaryDaemonError)
        primary.statusValue = helperStatus
        let coord = UninstallCoordinator(
            automation: seams, limit: seams, energy: seams, schedule: seams,
            primaryDaemon: primary,
            legacyDaemon: MockDaemon(log: log, label: "daemon.legacy", error: legacyDaemonError),
            loginItem: MockLogin(log: log, status: loginStatus, error: loginError),
            residue: seams, helper: seams, helperState: { helperState }, noBattery: { noBattery }, log: { _ in })
        return (coord, log, seams, primary)
    }

    private func err(_ msg: String) -> Error {
        NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: t0 — R5: the automation is quiesced before anything is restored

    func testAutomationIsQuiescedBeforeTheFirstRestore() async {
        let (coord, log) = makeCoordinator()
        await coord.run()
        XCTAssertEqual(log.calls.first, "quiesce")
        XCTAssertFalse(log.calls.contains("resume"), "a completed uninstall leaves it stopped")
    }

    func testAnAbortedUninstallResumesTheAutomation() async {
        let (coord, log) = makeCoordinator(energyOK: false)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "energy", "resume"])
    }

    // MARK: t1 — happy path runs all six steps strictly in order

    func testHappyPathRunsAllStepsInOrder() async {
        let (coord, log) = makeCoordinator()
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"])
        XCTAssertEqual(coord.steps.map(\.status), Array(repeating: .done, count: 6))
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t2 — a limit-restore failure runs NOTHING after step 1

    func testLimitFailureAbortsBeforeAnyOtherStep() async {
        let (coord, log) = makeCoordinator(limitOutcomes: [.issueFailed(.error(.launchFailed))])
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "resume"], "no energy/schedule/unregister call may follow a failed restore")
        if case .failed(let reason) = coord.steps[0].status {
            XCTAssertFalse(reason.isEmpty, "the failed step carries a user-facing reason")
        } else { XCTFail("step 1 must be failed") }
        XCTAssertEqual(coord.steps[1...].map(\.status), Array(repeating: .pending, count: 5))
        if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 1) } else { XCTFail("must abort at step 1") }
    }

    // MARK: t2b — a mismatch (Set ran, read-back differs) also aborts

    func testLimitMismatchAborts() async {
        let (coord, log) = makeCoordinator(limitOutcomes: [.mismatch(observed: 80)])
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "resume"])
        if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 1) } else { XCTFail() }
    }

    // MARK: t3 — an energy-restore failure runs no schedule/unregister

    func testEnergyFailureAbortsBeforeScheduleAndUnregister() async {
        let (coord, log) = makeCoordinator(energyOK: false)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "energy", "resume"])
        XCTAssertEqual(coord.steps[0].status, .done)
        if case .failed = coord.steps[1].status {} else { XCTFail("step 2 must be failed") }
        XCTAssertEqual(coord.steps[2...].map(\.status), Array(repeating: .pending, count: 4))
        if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 2) } else { XCTFail() }
    }

    // MARK: t4 — a schedule-clear failure runs no unregister

    func testScheduleFailureAbortsBeforeUnregister() async {
        let (coord, log) = makeCoordinator(scheduleOK: false)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "energy", "schedule", "resume"])
        XCTAssertEqual(coord.steps[0].status, .done)
        XCTAssertEqual(coord.steps[1].status, .done)
        if case .failed = coord.steps[2].status {} else { XCTFail("step 3 must be failed") }
        XCTAssertEqual(coord.steps[3...].map(\.status), Array(repeating: .pending, count: 3))
        if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 3) } else { XCTFail() }
    }

    // MARK: t5 — .busy triggers exactly ONE retry, then proceeds

    func testBusyRetriesExactlyOnceThenProceeds() async {
        let (coord, log) = makeCoordinator(limitOutcomes: [.busy, .applied])
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "waitIdle", "limit", "energy", "schedule", "readLimit",
                        "daemon.primary", "daemon.legacy", "login", "residue"],
                       "one wait + one retry, then the full teardown")
        XCTAssertEqual(coord.steps[0].status, .done)
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t5b — .busy that stays failing on the retry aborts (proves the retry is bounded to one)

    func testBusyRetryStillFailingAbortsWithoutSecondRetry() async {
        let (coord, log) = makeCoordinator(limitOutcomes: [.busy, .busy])
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "limit", "waitIdle", "limit", "resume"], "exactly one retry — never a second")
        if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 1) } else { XCTFail() }
    }

    // MARK: t6 — a legacy-plist unregister error is swallowed; teardown continues

    func testLegacyDaemonUnregisterErrorIsSwallowed() async {
        let (coord, log) = makeCoordinator(legacyDaemonError: err("legacy gone"))
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"],
                       "the legacy error must not stop login/residue")
        XCTAssertEqual(coord.steps[3].status, .done, "step 4 succeeds on the primary; the legacy error is best-effort")
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t6b — a PRIMARY daemon failure records .failed but does NOT abort steps 5–6

    func testPrimaryDaemonFailureContinuesTeardown() async {
        let (coord, log) = makeCoordinator(primaryDaemonError: err("smappservice denied"))
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"])
        if case .failed = coord.steps[3].status {} else { XCTFail("step 4 must record the primary failure") }
        XCTAssertEqual(coord.steps[4].status, .done, "login still unregisters")
        XCTAssertEqual(coord.steps[5].status, .done, "residue still removed")
        XCTAssertEqual(coord.terminal, .completed, "teardown steps 4–6 never abort")
    }

    // MARK: t6c — a login-item error records .failed but does NOT abort residue

    func testLoginUnregisterErrorContinuesToResidue() async {
        let (coord, log) = makeCoordinator(loginError: err("login denied"))
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"])
        if case .failed = coord.steps[4].status {} else { XCTFail("step 5 records the login failure") }
        XCTAssertEqual(coord.steps[5].status, .done, "residue still removed after a login-unregister failure")
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t7 — the terminal state reflects the per-step statuses (happy + aborted vectors)

    func testTerminalStateReflectsPerStepStatuses() async {
        let (happy, _) = makeCoordinator()
        await happy.run()
        XCTAssertEqual(happy.steps.count, 6)
        XCTAssertEqual(happy.steps.map(\.status), Array(repeating: .done, count: 6))
        XCTAssertEqual(happy.terminal, .completed)

        let (aborted, _) = makeCoordinator(scheduleOK: false)
        await aborted.run()
        XCTAssertEqual(aborted.steps[0].status, .done)
        XCTAssertEqual(aborted.steps[1].status, .done)
        if case .failed = aborted.steps[2].status {} else { XCTFail() }
        XCTAssertEqual(aborted.steps[3...].map(\.status), Array(repeating: .pending, count: 3))
    }

    // MARK: t8 — run() is idempotent; a second call after completion does nothing

    func testRunIsIdempotentAfterCompletion() async {
        let (coord, log) = makeCoordinator()
        await coord.run()
        let firstCalls = log.calls
        await coord.run()
        XCTAssertEqual(log.calls, firstCalls, "a second run() after completion must be a no-op")
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t8b — run() after an ABORT is also a no-op (retry needs a fresh instance)

    func testRunAfterAbortIsNoOp() async {
        let (coord, log) = makeCoordinator(scheduleOK: false)   // aborts at step 3
        await coord.run()
        let afterAbort = log.calls
        if case .aborted = coord.terminal {} else { XCTFail("must be aborted at step 3") }
        await coord.run()
        XCTAssertEqual(log.calls, afterAbort, "a re-run after abort is a no-op — a retry needs a fresh coordinator")
    }

    // MARK: t9 — a DEGRADED (as-set, read-back unavailable) restore is still success → teardown proceeds

    func testDegradedAppliedUnconfirmedRestoreProceeds() async {
        // RISK-1 / the success family: `.appliedUnconfirmed` means the Set physically landed but the
        // read-back was unavailable (degraded). didWrite is true, so the limit IS restored and the
        // teardown MUST proceed — never abort a degraded-but-written restore.
        let (coord, log) = makeCoordinator(limitOutcomes: [.appliedUnconfirmed])
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"])
        XCTAssertEqual(coord.steps[0].status, .done)
        XCTAssertEqual(coord.terminal, .completed)
    }

    // MARK: t9b — the limit is re-read before the unregister (a Set can land during steps 1–3)

    func testALimitLoweredDuringTheRunIsRestoredBeforeUnregister() async {
        let (coord, log) = makeCoordinator(limitReading: 80)
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "limit",
                        "daemon.primary", "daemon.legacy", "login", "residue"])
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testAFailedReRestoreAbortsBeforeUnregister() async {
        for reading in [80, nil] as [Int?] {
            let (coord, log) = makeCoordinator(limitOutcomes: [.applied, .mismatch(observed: 80)],
                                               limitReading: reading)
            await coord.run()
            XCTAssertEqual(log.calls,
                           ["quiesce", "preflight", "limit", "energy", "schedule", "readLimit", "limit", "resume"])
            if case .failed = coord.steps[0].status {} else { XCTFail("the limit step must say it failed") }
            XCTAssertEqual(coord.steps[3...].map(\.status), Array(repeating: .pending, count: 3))
            if case .aborted(let step, _) = coord.terminal { XCTAssertEqual(step, 1) } else { XCTFail() }
        }
    }

    // MARK: t10 — the manual-residue checklist copy for the pmset-repeat item is pinned
    //
    // Audit 2026-09 §2.H rank 1: `pmset repeat` is the ONE lever the app writes that has no System
    // Settings surface, so on a drag-to-Trash removal it is both harmful and invisible. The completed
    // panel discloses it as item 1. These assertions exist so the disclosure cannot be silently
    // watered down or the recovery command mistyped — the command has to be exactly runnable.

    func testRepeatingScheduleResidueDisclosureIsPinned() {
        XCTAssertEqual(UninstallCoordinator.repeatingScheduleInspectCommand, "pmset -g sched")
        XCTAssertEqual(UninstallCoordinator.repeatingScheduleRecoveryCommand, "sudo pmset repeat cancel")

        let notice = UninstallCoordinator.repeatingScheduleResidueNotice
        XCTAssertTrue(notice.contains(UninstallCoordinator.repeatingScheduleInspectCommand),
                      "the notice must name the ONLY way to see a repeating schedule")
        XCTAssertTrue(notice.contains("no System Settings page"),
                      "the whole reason this item leads the checklist is that it is invisible in Settings")
        XCTAssertFalse(UninstallCoordinator.repeatingScheduleRecoveryCommand.contains("\u{2019}"),
                       "no curly quotes in a command the user copy-pastes into a shell")
        XCTAssertFalse(notice.isEmpty)
    }

    // MARK: t11 — the step-4 failure copy must not claim that removing the app undoes settings
    //
    // The old wording ("Removing the app still stops it") was true of the daemon PROCESS and false of
    // everything the app had written; a future reader could build on the wrong premise.

    func testDaemonUnregisterFailureCopyDoesNotClaimSettingsAreUndone() async {
        let (coord, _) = makeCoordinator(primaryDaemonError: err("boom"))
        await coord.run()
        guard case .failed(let reason) = coord.steps[3].status else {
            return XCTFail("step 4 must record the primary-unregister failure")
        }
        XCTAssertTrue(reason.contains("doesn’t undo settings"),
                      "the copy must say removal stops the helper but does not undo settings")
        XCTAssertFalse(reason.contains("still stops it"),
                       "the retired wording implied removal was sufficient — it is not")
        XCTAssertEqual(coord.terminal, .completed, "a step-4 failure still never aborts the teardown")
    }
    // MARK: t12 — QA round 1, U2: the helper preflight runs before any Set

    func testHelperNotEnabledAbortsBeforeAnySet() async {
        for status in [DaemonServiceStatus.requiresApproval, .notRegistered, .notFound] {
            let (coord, log) = makeCoordinator(helperStatus: status)
            await coord.run()
            XCTAssertEqual(log.calls, ["quiesce", "resume"],
                           "\(status): no Set, no ping and no teardown without an enabled helper")
            XCTAssertEqual(coord.steps[0].status, .pending, "nothing was set")
            XCTAssertEqual(coord.steps[1].status, .failed(UninstallCoordinator.helperNotEnabledReason))
            XCTAssertEqual(coord.terminal,
                           .aborted(step: 2, reason: UninstallCoordinator.helperNotEnabledReason))
        }
    }

    func testHelperNotAnsweringAbortsBeforeAnySet() async {
        let (coord, log) = makeCoordinator(helperAnswers: false)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "resume"])
        XCTAssertEqual(coord.steps[0].status, .pending, "nothing was set")
        XCTAssertEqual(coord.steps[2...].map(\.status), Array(repeating: .pending, count: 4))
        XCTAssertEqual(coord.terminal,
                       .aborted(step: 2, reason: UninstallCoordinator.helperNotAnsweringReason))
    }

    // MARK: t13 — QA round 1, U3: monitoring only — no limit to restore

    func testNeverSetAndNotSetUpSkipsTheLimitRestore() async {
        let (coord, log) = makeCoordinator(restoreUnneeded: true)
        await coord.run()
        XCTAssertEqual(log.calls,
                       ["quiesce", "preflight", "energy", "schedule", "daemon.primary", "daemon.legacy", "login", "residue"],
                       "no Set and no re-read for a limit the app never changed")
        XCTAssertEqual(coord.steps.map(\.status), [.skipped] + Array(repeating: .done, count: 5),
                       "wave D, R-b: the skipped limit step shows as skipped, not ✓")
        XCTAssertEqual(coord.steps.map(\.title), UninstallCoordinator.stepTitles)
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testANoBatteryMacDoesNotNameAChargeLimit() async {
        // #35 follow-up (VM turn 2 N3): the skipped step says there is no limit here, not "Restore charge limit to 100%".
        let (coord, _) = makeCoordinator(restoreUnneeded: true, noBattery: true)
        await coord.run()
        XCTAssertEqual(coord.steps[0].title, UninstallCoordinator.noBatteryLimitTitle)
        XCTAssertEqual(coord.steps[0].status, .skipped)
        let (withBattery, _) = makeCoordinator(restoreUnneeded: true)
        await withBattery.run()
        XCTAssertEqual(withBattery.steps[0].title, UninstallCoordinator.stepTitles[0])
    }

    func testTheReReadKeepsStepOnesAnswerWhenTheSetupStateMovesMidRun() async {
        let (coord, log) = makeCoordinator(restoreUnneeded: true, restoreUnneededAfterFirstAsk: false)
        await coord.run()
        XCTAssertFalse(log.calls.contains("readLimit"), "step 1 skipped and nothing was set since: no re-read")
        XCTAssertFalse(log.calls.contains("limit"))
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testASetThatLandedAfterTheSkipBringsTheReReadBack() async {
        let (coord, log) = makeCoordinator(restoreUnneeded: true, custodyAbsent: false)
        await coord.run()
        XCTAssertTrue(log.calls.contains("readLimit"))
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testTheLimitSkipNeedsBothHalvesKnown() {
        let custody = LastSetCustody(value: 80, at: Date(timeIntervalSince1970: 0))
        let missing = SetupFlow.SetupState.missing(["Battery Limit 100"])
        XCTAssertTrue(LiveLimitRestoring.restoreIsUnneeded(custody: nil, custodyUnreadable: false, setup: missing))
        XCTAssertFalse(LiveLimitRestoring.restoreIsUnneeded(custody: custody, custodyUnreadable: false, setup: missing),
                       "the app set a limit: restore it")
        XCTAssertFalse(LiveLimitRestoring.restoreIsUnneeded(custody: nil, custodyUnreadable: true, setup: missing),
                       "an unreadable custody is not \"never set\"")
        for setup in [SetupFlow.SetupState.ready, .readyDegraded, .unknown, .listUnavailable(.failure),
                      .listUnavailable(.automationBlocked), .listUnavailable(.binaryAbsent)] {
            XCTAssertFalse(LiveLimitRestoring.restoreIsUnneeded(custody: nil, custodyUnreadable: false, setup: setup),
                           "\(setup) is operational or undetermined: restore as before")
        }
    }

    // MARK: t14 — QA round 1, wave D, R-b: a skipped step has its own mark and word

    func testOnlyASkippedStepCarriesTheWord() {
        XCTAssertEqual(UninstallCoordinator.StepStatus.skipped.word, "skipped")
        for status in [UninstallCoordinator.StepStatus.pending, .running, .done, .failed("x")] {
            XCTAssertNil(status.word, "\(status)")
        }
        XCTAssertNotEqual(UninstallCoordinator.StepStatus.skipped, .done)
    }

    // MARK: t15 — QA round 1, wave D, R-a: "Uninstall anyway" after the helper preflight stopped the run

    func testUninstallAnywayIsOfferedOnlyAfterTheHelperPreflightStop() async {
        let (notEnabled, _) = makeCoordinator(helperStatus: .requiresApproval)
        XCTAssertFalse(notEnabled.canUninstallAnyway, "not before a run")
        await notEnabled.run()
        XCTAssertTrue(notEnabled.canUninstallAnyway, "the default is still the safe stop; anyway is a second click")
        let (notAnswering, _) = makeCoordinator(helperAnswers: false)
        await notAnswering.run()
        XCTAssertTrue(notAnswering.canUninstallAnyway)
        for (coord, _) in [makeCoordinator(limitOutcomes: [.issueFailed(.error(.launchFailed))]), makeCoordinator(energyOK: false),
                           makeCoordinator(scheduleOK: false), makeCoordinator()] {
            await coord.run()
            XCTAssertFalse(coord.canUninstallAnyway, "a failed restore or a finished run offers no way past it")
        }
    }

    func testUninstallAnywaySkipsTheHelperStepsAndListsWhatItLeft() async {
        let (coord, log) = makeCoordinator(helperStatus: .requiresApproval)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "resume"])
        await coord.runAnyway()
        XCTAssertEqual(log.calls, ["quiesce", "resume",
                                   "quiesce", "limit", "readLimit", "daemon.primary", "daemon.legacy", "login", "residue"],
                       "no Energy Mode or schedule call — they need the helper (still not enabled: the re-check needs no round trip)")
        XCTAssertEqual(coord.steps.map(\.status), [.done, .skipped, .skipped, .done, .done, .done])
        XCTAssertEqual(coord.terminal, .completed)
        XCTAssertEqual(coord.notRestored, [UninstallCoordinator.energyNotRestored, UninstallCoordinator.scheduleNotRestored])
        XCTAssertFalse(coord.canUninstallAnyway)
    }

    func testUninstallAnywayStillStopsOnALimitThatWillNotRestore() async {
        let (coord, log) = makeCoordinator(limitOutcomes: [.issueFailed(.error(.launchFailed))], helperAnswers: false)
        await coord.run()
        await coord.runAnyway()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "resume", "quiesce", "preflight", "limit", "resume"],
                       "RISK-1: never tear down around an unrestored limit, on this route too")
        if case .failed = coord.steps[0].status {} else { XCTFail("step 1 failed, got \(coord.steps[0].status)") }
        if case .aborted(step: 1, _) = coord.terminal {} else { XCTFail("aborted on step 1, got \(coord.terminal)") }
        XCTAssertTrue(coord.notRestored.isEmpty)
        XCTAssertFalse(log.calls.contains("daemon.primary"))
    }

    func testUninstallAnywayKeepsTheLimitSkipWhenThereIsNoLimitToRestore() async {
        let (coord, log) = makeCoordinator(helperStatus: .notRegistered, restoreUnneeded: true)
        await coord.run()
        await coord.runAnyway()
        XCTAssertFalse(log.calls.contains("limit"))
        // Wave E fix round 1 (review M-1): a `.notRegistered` helper has nothing to unregister, so step 4 is skipped.
        XCTAssertEqual(coord.steps.map(\.status), [.skipped, .skipped, .skipped, .skipped, .done, .done])
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testRunAnywayDoesNothingWithoutThePreflightStop() async {
        let (coord, log) = makeCoordinator()
        await coord.runAnyway()
        XCTAssertTrue(log.calls.isEmpty)
        XCTAssertEqual(coord.terminal, .notStarted)
    }

    // MARK: t16 — wave D fix round 1 (review I-1): "anyway" checks the helper again; the stop can be tried again

    func testUninstallAnywayTakesTheFullRouteWhenTheHelperWasApprovedSinceTheStop() async {
        let (coord, log, _, primary) = makeCoordinatorAndSeams(helperStatus: .requiresApproval)
        await coord.run()
        XCTAssertTrue(coord.canUninstallAnyway)
        primary.statusValue = .enabled          // the user followed the stop's advice
        await coord.runAnyway()
        XCTAssertEqual(log.calls, ["quiesce", "resume",
                                   "quiesce", "preflight", "limit", "energy", "schedule", "readLimit",
                                   "daemon.primary", "daemon.legacy", "login", "residue"],
                       "the helper answers now, so Energy Mode and the schedule are restored after all")
        XCTAssertEqual(coord.steps.map(\.status), Array(repeating: .done, count: 6))
        XCTAssertEqual(coord.terminal, .completed)
        XCTAssertTrue(coord.notRestored.isEmpty, "nothing was left as it is")
    }

    func testUninstallAnywayTakesTheFullRouteWhenTheHelperAnswersAgain() async {
        let (coord, log, seams, _) = makeCoordinatorAndSeams(helperAnswers: false)
        await coord.run()
        seams.helperAnswersValue = true
        await coord.runAnyway()
        XCTAssertTrue(log.calls.contains("energy") && log.calls.contains("schedule"))
        XCTAssertTrue(coord.notRestored.isEmpty)
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testUninstallAnywayStillSkipsTheHelperStepsWhileTheHelperIsStillOff() async {
        let (coord, log, _, _) = makeCoordinatorAndSeams(helperAnswers: false)
        await coord.run()
        await coord.runAnyway()
        XCTAssertEqual(log.calls, ["quiesce", "preflight", "resume",
                                   "quiesce", "preflight", "limit", "readLimit",
                                   "daemon.primary", "daemon.legacy", "login", "residue"])
        XCTAssertEqual(coord.steps.map(\.status), [.done, .skipped, .skipped, .done, .done, .done])
        XCTAssertEqual(coord.notRestored, [UninstallCoordinator.energyNotRestored, UninstallCoordinator.scheduleNotRestored])
    }

    func testTryAgainResetsAStoppedUninstallSoItCanRunAgain() async {
        let (coord, log, _, primary) = makeCoordinatorAndSeams(helperStatus: .requiresApproval)
        await coord.run()
        XCTAssertTrue(coord.canTryAgain)
        primary.statusValue = .enabled
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "resume"], "a stopped run is not re-run by itself")
        coord.tryAgain()
        XCTAssertEqual(coord.terminal, .notStarted)
        XCTAssertEqual(coord.steps.map(\.status), Array(repeating: .pending, count: 6))
        XCTAssertFalse(coord.canTryAgain)
        await coord.run()
        XCTAssertEqual(coord.terminal, .completed)
        XCTAssertTrue(log.calls.contains("energy") && log.calls.contains("schedule"))
    }

    func testTryAgainIsOfferedOnEveryStopAndNothingElse() async {
        for (coord, _) in [makeCoordinator(helperAnswers: false), makeCoordinator(limitOutcomes: [.issueFailed(.error(.launchFailed))]),
                           makeCoordinator(energyOK: false), makeCoordinator(scheduleOK: false)] {
            XCTAssertFalse(coord.canTryAgain, "not before a run")
            await coord.run()
            XCTAssertTrue(coord.canTryAgain, "every stop says \"try again\" and nothing was torn down")
        }
        let (done, log) = makeCoordinator()
        await done.run()
        XCTAssertFalse(done.canTryAgain)
        done.tryAgain()
        XCTAssertEqual(done.terminal, .completed, "a finished uninstall is never reset")
        XCTAssertEqual(log.calls.filter { $0 == "quiesce" }.count, 1)
    }

    // MARK: t17 — wave D fix round 1 (review M-1): a skipped step that a later re-read did set is done

    func testASkippedLimitStepTheReReadRestoredIsDone() async {
        let (coord, log) = makeCoordinator(limitReading: 80, restoreUnneeded: true, custodyAbsent: false)
        await coord.run()
        XCTAssertEqual(log.calls.filter { $0 == "limit" }.count, 1, "the re-read set 100")
        XCTAssertEqual(coord.steps[0].status, .done, "the Set ran, so the step is not \"skipped\"")
        XCTAssertEqual(coord.terminal, .completed)
    }

    func testASkippedLimitStepStaysSkippedWhenTheReReadFindsNothingToDo() async {
        let (coord, log) = makeCoordinator(restoreUnneeded: true)
        await coord.run()
        XCTAssertFalse(log.calls.contains("limit"))
        XCTAssertEqual(coord.steps[0].status, .skipped)
    }

    // MARK: t18 — wave D fix round 1 (review M-2): the anyway copy claims only what the code does

    func testTheAnywayCopyClaimsNoLimitSetAndNoOneChangedEnergyMode() {
        XCTAssertFalse(UninstallCoordinator.uninstallAnywayCaption.contains("is still set back"))
        XCTAssertTrue(UninstallCoordinator.uninstallAnywayCaption.contains("if Battery changed it"))
        XCTAssertFalse(UninstallCoordinator.energyNotRestored.contains("If you changed it"))
        XCTAssertEqual(UninstallCoordinator.energyNotRestored,
                       "Energy Mode is left as it is — set it in System Settings → Battery if you want it changed.")
    }

    // MARK: t19 — wave E (VM live test 2026-12-24, F9): the stop names the actual cause, once

    func testACopyOutsideApplicationsStopsWithItsOwnCause() async {
        // The VM: a copy outside Applications, the helper not enabled. "Allow Battery in Login Items" cannot help it.
        let (coord, log) = makeCoordinator(helperStatus: .notRegistered, helperState: .untrustedLocation)
        await coord.run()
        XCTAssertEqual(log.calls, ["quiesce", "resume"], "nothing was set")
        XCTAssertEqual(coord.terminal, .aborted(step: 2, reason: UninstallCoordinator.helperUntrustedCopyReason))
        XCTAssertTrue(UninstallCoordinator.helperUntrustedCopyReason.contains("Open Battery from Applications"))
        XCTAssertFalse(UninstallCoordinator.helperUntrustedCopyReason.contains("Login Items"))
        XCTAssertTrue(coord.canUninstallAnyway, "nothing was changed, so the second click is offered")
    }

    func testEachRegistrationProblemHasItsOwnStop() {
        XCTAssertEqual(UninstallCoordinator.notEnabledReason(for: .signatureMismatch), UninstallCoordinator.helperSignatureReason)
        XCTAssertEqual(UninstallCoordinator.notEnabledReason(for: .needsManualReset), UninstallCoordinator.helperStuckReason)
        XCTAssertEqual(UninstallCoordinator.notEnabledReason(for: .requiresApproval), UninstallCoordinator.helperNotEnabledReason)
        XCTAssertEqual(UninstallCoordinator.notEnabledReason(for: nil), UninstallCoordinator.helperNotEnabledReason)
    }

    func testAnUntrustedCopyStopsEvenWhenARegistrationReadsEnabled() async {
        let (coord, log) = makeCoordinator(helperStatus: .enabled, helperState: .untrustedLocation)
        await coord.run()
        XCTAssertFalse(log.calls.contains("limit"))
        XCTAssertEqual(coord.terminal, .aborted(step: 2, reason: UninstallCoordinator.helperUntrustedCopyReason))
    }

    func testTheStopParagraphIsShownOnce() async {
        let (coord, _) = makeCoordinator(helperStatus: .requiresApproval)
        await coord.run()
        XCTAssertNil(coord.shownReason(for: coord.steps[1]), "the stop panel carries it; the step row does not repeat it")
        let (done, _) = makeCoordinator(primaryDaemonError: err("boom"))
        await done.run()
        XCTAssertEqual(done.shownReason(for: done.steps[3]), UninstallCoordinator.helperUnregisterFailedReason,
                       "a teardown failure is shown under its own step")
    }

    // MARK: t20 — wave E, F10: the "Uninstall anyway" result is honest

    func testALoginItemThatWasNeverOnIsSkipped() async {
        let (coord, log) = makeCoordinator(loginStatus: .notRegistered)
        await coord.run()
        XCTAssertFalse(log.calls.contains("login"), "nothing to remove, nothing attempted")
        XCTAssertEqual(coord.steps[4].status, .skipped)
        XCTAssertFalse(coord.completedPartly, "every step finished or had nothing to do")
    }

    func testFailuresUsePlainWordsAndTheSystemTextGoesToTheLog() async {
        final class Lines { var all: [String] = [] }
        let lines = Lines()
        let log = OrderLog()
        let seams = MockSeams(log: log, limitOutcomes: [.applied], energyOK: true, scheduleOK: true)
        seams.limitReading = 100
        seams.helperAnswersValue = true
        let primary = MockDaemon(log: log, label: "daemon.primary", error: err("Operation not permitted"))
        primary.statusValue = .enabled
        let coord = UninstallCoordinator(
            automation: seams, limit: seams, energy: seams, schedule: seams, primaryDaemon: primary,
            legacyDaemon: MockDaemon(log: log, label: "daemon.legacy", error: nil),
            loginItem: MockLogin(log: log, status: .enabled, error: err("Operation not permitted")),
            residue: seams, helper: seams, log: { lines.all.append($0) })
        await coord.run()
        XCTAssertEqual(coord.steps[3].status, .failed(UninstallCoordinator.helperUnregisterFailedReason))
        XCTAssertEqual(coord.steps[4].status, .failed(UninstallCoordinator.loginItemRemoveFailedReason))
        for step in coord.steps { XCTAssertFalse("\(step.status)".contains("Operation not permitted")) }
        XCTAssertEqual(lines.all.filter { $0.contains("Operation not permitted") }.count, 2)
        XCTAssertTrue(coord.completedPartly, "no green headline over a failed step")
    }

    func testTheAnywayRouteIsPartlyDone() async {
        let (coord, _, _, _) = makeCoordinatorAndSeams(helperStatus: .requiresApproval)
        await coord.run()
        await coord.runAnyway()
        XCTAssertEqual(coord.terminal, .completed)
        XCTAssertFalse(coord.notRestored.isEmpty)
        XCTAssertTrue(coord.completedPartly, "Energy Mode and the schedule were not restored")
        XCTAssertNotEqual(UninstallCoordinator.partlyDoneHeadline, UninstallCoordinator.completedHeadline)
    }

    func testTheByHandStepsCiteNoSourceTreePath() {
        XCTAssertFalse(UninstallCoordinator.helperFolderRemoveCommand.contains("scripts/"))
        XCTAssertFalse(UninstallCoordinator.helperFolderResidueNotice.contains("scripts/"))
        XCTAssertTrue(UninstallCoordinator.helperFolderRemoveCommand.hasPrefix("sudo rm -rf \"/Library/Application Support/"))
        XCTAssertTrue(UninstallCoordinator.helperFolderRemoveCommand.hasSuffix("/\(BatteryAppIDs.app)\""))
    }

    // MARK: t21 — wave E fix round 1 (review M-1): a never-registered helper is skipped, not failed

    func testStepFourSkipsAHelperThatWasNeverRegistered() async {
        for status in [DaemonServiceStatus.notRegistered, .notFound] {
            let (coord, log, _, primary) = makeCoordinatorAndSeams(helperStatus: status)
            primary.error = err("Operation not permitted")
            await coord.run()          // the preflight stops it
            await coord.runAnyway()
            XCTAssertFalse(log.calls.contains("daemon.primary"), "\(status): nothing to unregister")
            XCTAssertEqual(coord.steps[3].status, .skipped, "\(status)")
        }
        let (coord, log, _, _) = makeCoordinatorAndSeams(helperStatus: .requiresApproval)
        await coord.run()
        await coord.runAnyway()
        XCTAssertTrue(log.calls.contains("daemon.primary"), "a helper awaiting approval IS registered")
    }
}
