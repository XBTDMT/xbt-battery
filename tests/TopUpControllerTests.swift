import XCTest

/// Sprint 4.F (#8): the full Top Up lifecycle matrix (SPEC sec 2), driven against a real engine
/// (scripted MockShortcutRunner) + injected reading/store/now seams. Every edge is named.
@MainActor
final class TopUpControllerTests: XCTestCase {

    // MARK: - seams

    final class ReadingBox { var soc: Int?; var onAC: Bool?
        init(soc: Int?, onAC: Bool?) { self.soc = soc; self.onAC = onAC } }
    final class NowBox { var t: Date; init(_ t: Date) { self.t = t } }
    final class MemTopUpStore: TopUpStoring, @unchecked Sendable {
        private let lock = NSLock(); private var s: TopUpState?
        private(set) var clears = 0
        init(_ s: TopUpState? = nil) { self.s = s }
        func load() -> TopUpState? { lock.lock(); defer { lock.unlock() }; return s }
        func save(_ x: TopUpState) { lock.lock(); s = x; lock.unlock() }
        func clear() { lock.lock(); s = nil; clears += 1; lock.unlock() }
    }

    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private func setOutcome() -> MockShortcutRunner.Scripted { .init(.success(stdout: "")) }
    private func getOutcome(_ v: Int) -> MockShortcutRunner.Scripted { .init(.success(stdout: ""), file: String(v)) }

    /// Engine at `baseline`, a controller wired to the boxes. Paused via a seeded capture.
    private func make(baseline: Int, soc: Int, onAC: Bool = true, paused: Bool = false,
                      store: MemTopUpStore = MemTopUpStore(), now: Date? = nil,
                      custody: LastSetCustody? = nil)
    async -> (TopUpController, ChargeLimitEngine, MockShortcutRunner, ReadingBox, NowBox, MemTopUpStore) {
        let mock = MockShortcutRunner([getOutcome(baseline)])
        let capture = paused ? MockPauseCaptureStore(PauseCapture(pausedFromLimit: baseline, pauseTarget: 80, capturedAt: base))
                             : MockPauseCaptureStore()
        let engine = ChargeLimitEngine(runner: mock, captureStore: capture,
                                       custodyStore: MockLastSetCustodyStore(custody),
                                       clock: MockMonotonicClock(box: MockClockBox(0)))
        await engine.sync(.popoverOpen)   // engine.limit = baseline
        let reading = ReadingBox(soc: soc, onAC: onAC)
        let nowBox = NowBox(now ?? base)
        let controller = TopUpController(engine: engine,
                                         reading: { TopUpController.Reading(soc: reading.soc, onAC: reading.onAC) },
                                         store: store, now: { nowBox.t })
        return (controller, engine, mock, reading, nowBox, store)
    }

    // MARK: - happy path

    func testHappyPath_climbToFullThenRevert() async {
        let (c, engine, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100),   // Set 100
                     getOutcome(100),                  // pre-revert Get
                     setOutcome(), getOutcome(80)])    // revert Set 80
        let start = await c.topUp()
        XCTAssertEqual(start, .started, "the start succeeded (climbing)")
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertEqual(engine.limit, .known(100), "climb leg sets 100")
        reading.soc = 100
        await c.evaluate()                              // full → revert
        XCTAssertEqual(engine.limit, .known(80), "reverted to the captured 80")
        XCTAssertEqual(engine.lastCommandSource, .topUp, "revert leg is .topUp")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up: limit restored to 80%")
        XCTAssertNil(store.load(), "persisted state cleared on completion")
    }

    // MARK: - uninstall suspension (R5)

    func testASuspendedTopUpNeitherRevertsNorRetries() async {
        let (c, engine, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        c.suspendAutomation()
        XCTAssertTrue(c.automationSuspended)
        reading.soc = 100
        let calls = mock.invocationNames.count
        await c.evaluate()
        XCTAssertEqual(mock.invocationNames.count, calls, "no Shortcut call while suspended")
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertEqual(store.load()?.capturedLimit, 80)

        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        c.resumeAutomation()
        XCTAssertFalse(c.automationSuspended)
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertEqual(c.phase, .idle)
    }

    /// A revert that is already past `evaluate()` (here Cancel, which does not go through it) reads the
    /// limit and then stops short of the Set, from either phase it can start in.
    func testARevertSuspendedAtItsReadMakesNoSetAndKeepsTheRecord() async {
        let (c, engine, mock, _, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        c.suspendAutomation()
        mock.script([getOutcome(100)])
        await c.cancel()
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 80"))
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertEqual(store.load()?.capturedLimit, 80)
        XCTAssertTrue(engine.topUpInProgress)
    }

    func testASuspendedRevertPendingIsNotRetried() async {
        let (c, engine, mock, now, store) = await makeRevertPending()
        c.suspendAutomation()
        now.t = now.t.addingTimeInterval(61)
        let calls = mock.invocationNames.count
        await c.evaluate()
        XCTAssertEqual(mock.invocationNames.count, calls)
        XCTAssertEqual(c.phase, .revertPending)
        XCTAssertNotNil(store.load())
        XCTAssertTrue(engine.topUpInProgress)
    }

    // MARK: - unplug

    func testUnplugMidClimb_cancelsAndRestores() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.topUp()
        reading.onAC = false
        await c.evaluate()                              // unplug → restore
        XCTAssertEqual(engine.limit, .known(80), "unplug restores the capture immediately")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up ended — unplugged. Limit restored.")
    }

    // MARK: - external change mid-climb (no restore)

    func testExternalChangeMidClimb_cancelsNoRestore() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])    // Set 100 only
        await c.topUp()
        // Simulate an external/manual change to 90 mid-climb (a re-sync reads it). B-arc B5: `.wake`
        // rather than `.popoverOpen` — the harness already spent this engine's popover-open budget
        // seeding the baseline, and the trigger is incidental here (both read and adopt identically).
        mock.script([getOutcome(90)])
        await engine.sync(.wake)
        XCTAssertEqual(engine.limit, .known(90))
        await c.evaluate()                              // limit != 100 → cancel, NO restore
        XCTAssertEqual(engine.limit, .known(90), "their value stands; no restore Set")
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 80"), "no restore was issued")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
    }

    // MARK: - cancel button

    /// REGRESSION (owner-reported 2026-08-12): a climb that can never progress must still be escapable.
    /// On macOS 27 a stale sub-limit hold (NotChargingReason 0x01000000) IGNORES the raise to 100, so the
    /// battery sits on AC at the old ceiling with InstantAmperage 0 and SoC never moves. Every one of
    /// `evaluate()`'s self-exits is then unreachable — still on AC, limit still 100, SoC < 100 — so the
    /// climb holds until the 12 h TTL. Verified live: 80% / AC attached / not charging / limit 100.
    func testStalledClimbNeverSelfExits_butCancelAlwaysEscapes() async {
        let (c, engine, mock, reading, _, store) = await make(baseline: 80, soc: 80)
        mock.script([setOutcome(), getOutcome(100)])
        let start = await c.topUp()
        XCTAssertEqual(start, .started)
        XCTAssertEqual(engine.limit, .known(100), "the ceiling was raised")
        XCTAssertEqual(c.phase, .climbing)

        // The hold ignores the raise: still on AC, limit still 100, SoC pinned at the old ceiling.
        // Drive the watcher repeatedly — this is what the snapshot loop does, and it changes nothing.
        for _ in 0..<5 {
            await c.evaluate()
            XCTAssertEqual(c.phase, .climbing, "no self-exit is reachable while the hold persists")
        }
        XCTAssertTrue(c.isInProgress, "so the spinner stays up…")
        XCTAssertNotNil(store.load(), "…and the state persists, surviving relaunch")
        XCTAssertTrue(c.canCancel, "Cancel MUST be offered — it is the only way out short of the TTL")

        // The escape hatch: restores the captured ceiling and clears the persisted state.
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.cancel()
        XCTAssertEqual(engine.limit, .known(80), "the owner's real limit is restored")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertFalse(c.isInProgress, "spinner cleared")
        XCTAssertFalse(c.canCancel)
        XCTAssertNil(store.load(), "and nothing is left to resume on the next launch")
        _ = reading
    }

    /// Cancel is offered ONLY while climbing — never during an in-flight Set, which it would not interrupt.
    func testCanCancelOnlyWhileClimbing() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 80, soc: 90)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertFalse(c.canCancel, "nothing to cancel when idle")

        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        XCTAssertTrue(c.canCancel, "climbing → offered")

        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.cancel()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertFalse(c.canCancel, "back to idle → withdrawn")
        XCTAssertEqual(engine.limit, .known(80))
    }

    func testCancelButton_revertsViaPreVerifiedPath() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.topUp()
        await c.cancel()
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up cancelled. Limit restored.")
    }

    // MARK: - pre-revert mismatch

    func testPreRevertMismatch_abortsNoRestore() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100),     // Set 100
                     getOutcome(90)])                    // pre-revert Get returns 90 (changed mid-flight)
        await c.topUp()
        reading.soc = 100
        await c.evaluate()                              // full → revert → pre-Get mismatch → abort
        XCTAssertEqual(engine.limit, .known(90), "pre-revert Get adopted 90; no restore over it")
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 80"))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
    }

    // MARK: - relaunch

    func testRelaunchResume_limitStill100ResumesWatching() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let (c, _, mock, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        mock.script([getOutcome(100)])                  // resume Get → still 100
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .climbing, "still 100 → resume watching")
        XCTAssertEqual(c.capturedLimit, 80)
    }

    func testRelaunchCancel_limitChangedCancelsNoRestore() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let (c, engine, mock, _, _, _) = await make(baseline: 90, soc: 95, store: store)
        mock.script([getOutcome(90)])                   // resume Get → 90 (world changed)
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .idle, "changed → cancel, no restore")
        XCTAssertEqual(engine.limit, .known(90))
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 80"))
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
    }

    // MARK: - TTL

    func testTTL_olderThan12hCancelsWithRestoreAttempt() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-13 * 3600)))
        let (c, engine, mock, _, _, _) = await make(baseline: 100, soc: 100, store: store, now: base)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])   // pre-Get 100 → restore 80
        await c.resumeOnLaunch()
        XCTAssertEqual(engine.limit, .known(80), "a forgotten Top Up restores, not pins 100")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up timed out — restoring your limit.")
    }

    // MARK: - paused

    func testPaused_topUpRefusedWithHint() async {
        let (c, _, mock, _, _, _) = await make(baseline: 80, soc: 90, paused: true)
        XCTAssertTrue(c.phase == .idle)
        let start = await c.topUp()
        XCTAssertEqual(start, .refusedPaused, "paused refuses with the resume hint")
        XCTAssertEqual(c.phase, .idle, "contradictory intents refused, not reconciled")
        XCTAssertEqual(c.note, "Resume charging first")
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 100"), "no Set while paused")
    }

    // MARK: - pause during a Top Up (redman 2026-12-23: the 100 was captured as the limit to restore)

    func testPauseDuringATopUpIsRefusedAndTheLimitLandsBackOn80() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        let p = await engine.pause()
        XCTAssertEqual(p, .busy)
        XCTAssertFalse(engine.isPaused)
        XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUp)
        XCTAssertFalse(mock.invocationNames.contains("Battery Limit 80"), "no pause Set ran")
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.cancel()
        XCTAssertEqual(engine.limit, .known(80), "the user's limit comes back, not 100")
        XCTAssertFalse(engine.topUpInProgress)
    }

    func testTheEngineFlagFollowsEveryTopUpPhase() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        XCTAssertFalse(engine.topUpInProgress, "idle")
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.topUp()
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertTrue(engine.topUpInProgress, "climbing")
        reading.soc = 100
        await c.evaluate()                              // full → revert → idle
        XCTAssertEqual(c.phase, .idle)
        XCTAssertFalse(engine.topUpInProgress, "idle again")

        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let (relaunched, engine2, mock2, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        mock2.script([getOutcome(100)])
        await relaunched.resumeOnLaunch()
        XCTAssertEqual(relaunched.phase, .climbing)
        XCTAssertTrue(engine2.topUpInProgress, "a resumed climb is a Top Up too")
    }

    // MARK: - the launch window (a saved record, resumeOnLaunch not yet run)

    final class UnreadableTopUpStore: TopUpStoring, @unchecked Sendable {
        private let lock = NSLock(); private var present = true
        func load() -> TopUpState? { nil }
        func save(_ x: TopUpState) {}
        func clear() {}
        func loadDetailed() -> TopUpStateLoad { lock.lock(); defer { lock.unlock() }; return present ? .unreadable : .none }
        func setAsideUnreadable() { lock.lock(); present = false; lock.unlock() }
    }

    private func savedRecord(ageSeconds: TimeInterval = 3600) -> MemTopUpStore {
        MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-ageSeconds)))
    }

    func testPauseDuringLaunchRestoreWindowIsRefused() async {
        for (readBack, stillTopUp) in [(100, true), (80, false)] {
            let (c, engine, mock, _, _, _) = await make(baseline: 100, soc: 95, store: savedRecord())
            XCTAssertEqual(c.phase, .idle, "resumeOnLaunch has not run")
            let p = await engine.pause()
            XCTAssertEqual(p, .busy)
            XCTAssertFalse(engine.isPaused)
            XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUpNoCancel,
                           "wave D, R-c: no Cancel is offered before the launch read, so no \"or cancel it\"")
            XCTAssertEqual(mock.invocationNames, ["Battery Limit Get"], "no pause Set ran")
            mock.script([getOutcome(readBack)])
            await c.resumeOnLaunch()
            XCTAssertEqual(engine.topUpInProgress, stillTopUp, "Get \(readBack)")
            XCTAssertEqual(engine.engineNote == ChargeStatusStrings.pauseRefusedDuringTopUp, stillTopUp,
                           "the refusal note goes when the Top Up ends")
        }
    }

    func testResumeOnLaunchAlwaysSyncsTheFlag() async {
        // No record by the time it runs.
        let gone = savedRecord()
        let (c1, e1, _, _, _, _) = await make(baseline: 100, soc: 95, store: gone)
        XCTAssertTrue(e1.topUpInProgress)
        gone.clear()
        await c1.resumeOnLaunch()
        XCTAssertFalse(e1.topUpInProgress, "nothing to do")

        // Unreadable record: held until resumeOnLaunch sets it aside.
        let mock = MockShortcutRunner([getOutcome(100)])
        let e2 = ChargeLimitEngine(runner: mock, captureStore: MockPauseCaptureStore(),
                                   custodyStore: MockLastSetCustodyStore(),
                                   clock: MockMonotonicClock(box: MockClockBox(0)))
        let c2 = TopUpController(engine: e2, reading: { TopUpController.Reading(soc: 95, onAC: true) },
                                 store: UnreadableTopUpStore(), now: { Date() })
        XCTAssertTrue(e2.topUpInProgress)
        await c2.resumeOnLaunch()
        XCTAssertFalse(e2.topUpInProgress, "unreadable")

        // TTL expired: restored, and restore failed.
        for restore in [setOutcome(), MockShortcutRunner.Scripted(.missingShortcut)] {
            let (c, e, m, _, _, _) = await make(baseline: 100, soc: 95, store: savedRecord(ageSeconds: 13 * 3600))
            m.script([getOutcome(100), restore, getOutcome(80)])
            await c.resumeOnLaunch()
            let failed = restore.outcome == .missingShortcut
            XCTAssertEqual(c.phase, failed ? .revertPending : .idle)
            XCTAssertEqual(e.topUpInProgress, failed, "timed out; held only while the restore is owed")
        }

        // No readable limit and no custody: the restore path.
        let dead = MockShortcutRunner([]); dead.fallback = .init(.missingShortcut)
        let e3 = ChargeLimitEngine(runner: dead, captureStore: MockPauseCaptureStore(),
                                   custodyStore: MockLastSetCustodyStore(),
                                   clock: MockMonotonicClock(box: MockClockBox(0)))
        let c3 = controller(e3, store: savedRecord())
        XCTAssertTrue(e3.topUpInProgress)
        await c3.resumeOnLaunch()
        XCTAssertEqual(c3.phase, .revertPending)
        XCTAssertTrue(e3.topUpInProgress, "no witness, restore failed: still owed")
        // The stale (Get 80) and still-climbing (Get 100) exits are in the window test above.
    }

    func testSkippedLaunchResumeReleasesPauseAndKeepsTheRecord() async {
        let store = savedRecord()
        let (c, engine, _, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        _ = await engine.pause()
        c.abandonLaunchResume()
        XCTAssertFalse(engine.topUpInProgress, "nothing will restore this session")
        XCTAssertNil(engine.engineNote)
        XCTAssertNotNil(store.load(), "the record waits for the next launch")
    }

    func testNoSavedRecordLeavesPauseAvailableAtLaunch() async {
        let (_, engine, _, _, _, _) = await make(baseline: 80, soc: 90)
        XCTAssertFalse(engine.topUpInProgress)
    }

    func testTopUpNeverOverwritesASavedBaseline() async {
        // In the launch window: nothing happens, the restore resumes the Top Up itself.
        let store = savedRecord()
        let (c, engine, mock, reading, _, _) = await make(baseline: 100, soc: 95, store: store)
        let saved = store.load()
        let early = await c.topUp()
        XCTAssertEqual(early, .alreadyInProgress)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(store.load(), saved, "the record is untouched")
        XCTAssertEqual(mock.invocationNames, ["Battery Limit Get"], "no Set")
        mock.script([getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.resumeOnLaunch()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80))

        // After a skipped resume: the new Top Up reuses the saved 80, not the 100 it reads.
        let skippedStore = savedRecord()
        let (c2, engine2, mock2, reading2, _, _) = await make(baseline: 100, soc: 95, store: skippedStore)
        c2.abandonLaunchResume()
        mock2.script([setOutcome(), getOutcome(100)])
        let start = await c2.topUp()
        XCTAssertEqual(start, .started)
        XCTAssertEqual(skippedStore.load()?.capturedLimit, 80)
        mock2.script([getOutcome(100), setOutcome(), getOutcome(80)])
        reading2.soc = 100
        await c2.evaluate()
        XCTAssertEqual(engine2.limit, .known(80))
        XCTAssertNil(skippedStore.load())
    }

    func testTopUpAfterAManualSetUsesTheNewLimit() async {
        let store = savedRecord()
        let (c, engine, mock, reading, _, _) = await make(baseline: 100, soc: 95, store: store)
        c.abandonLaunchResume()
        mock.script([setOutcome(), getOutcome(90)])
        _ = await engine.userSetLimit(90)                // the user's new intent
        mock.script([setOutcome(), getOutcome(100)])
        let start = await c.topUp()
        XCTAssertEqual(start, .started)
        XCTAssertEqual(store.load()?.capturedLimit, 90, "the stale record is replaced")
        mock.script([getOutcome(100), setOutcome(), getOutcome(90)])
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(90))
        XCTAssertNil(store.load())
    }

    func testAFailedTopUpKeepsASavedBaseline() async {
        let store = savedRecord()
        let (c, _, mock, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        c.abandonLaunchResume()
        mock.fallback = .init(.missingShortcut)
        mock.script([.init(.missingShortcut), .init(.missingShortcut)])   // Set 100 and its retry
        let start = await c.topUp()
        XCTAssertEqual(start, .couldNotStart)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(store.load()?.capturedLimit, 80, "the limit may still be 100; 80 must survive")
    }

    // MARK: - full at start (near no-op)

    // MARK: - 4.I addendum: relaunch-resume consults the persisted custody when the Get is degraded

    private func degradedEngine(custodyValue: Int) -> ChargeLimitEngine {
        let mock = MockShortcutRunner([]); mock.fallback = .init(.missingShortcut)   // no Get
        return ChargeLimitEngine(runner: mock, captureStore: MockPauseCaptureStore(),
                                 custodyStore: MockLastSetCustodyStore(LastSetCustody(value: custodyValue, at: base)),
                                 clock: MockMonotonicClock(box: MockClockBox(0)))
    }
    private func controller(_ engine: ChargeLimitEngine, store: MemTopUpStore) -> TopUpController {
        let reading = ReadingBox(soc: 95, onAC: true); let nowBox = NowBox(base)
        return TopUpController(engine: engine,
                               reading: { TopUpController.Reading(soc: reading.soc, onAC: reading.onAC) },
                               store: store, now: { nowBox.t })
    }

    func testRelaunchResumeViaCustody_degraded() async {
        // Active Top Up persisted; custody == 100 (the climb's Set); Get unavailable.
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let engine = degradedEngine(custodyValue: 100)
        XCTAssertEqual(engine.limit, .known(100), "custody restored on relaunch")
        let c = controller(engine, store: store)
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .climbing, "custody == 100 → resume watching despite no Get")
        XCTAssertEqual(c.capturedLimit, 80)
    }

    func testRelaunchCancelWhenCustodyDiverged_degraded() async {
        // custody == 90 ≠ 100 → the climb is no longer intact → cancel, no restore.
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let c = controller(degradedEngine(custodyValue: 90), store: store)
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .idle, "diverged custody → cancel")
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
    }

    // MARK: - 4.I degraded revert (Get unavailable → proceed on LastSetTracker custody + caveat)

    func testDegradedRevert_proceedsWithCaveat() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])   // verified climb to 100
        await c.topUp()
        XCTAssertEqual(engine.limit, .known(100))
        reading.soc = 100
        // Revert with NO working Get (27.0 removed the action): pre-revert Get + the revert Set's
        // read-verify both fall to .missingShortcut → degraded.
        mock.fallback = .init(.missingShortcut)
        mock.script([.init(.missingShortcut),          // pre-revert Get → engine.limit = .unknown
                     setOutcome()])                    // revert Set 80 (read-verify Get → fallback missing)
        await c.evaluate()                             // full → revert PROCEEDS in degraded mode
        XCTAssertEqual(engine.limit, .known(80), "revert proceeded on LastSetTracker custody, not cancelled")
        XCTAssertEqual(engine.lastCommandSource, .topUp)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertTrue(c.note?.contains("read-back unavailable") ?? false,
                      "the degraded caveat rides the Top Up status: \(c.note ?? "nil")")
    }

    // MARK: - audit A1 (00-AUDIT item 2): revert/start consume the keystone CommandOutcome instead of
    // reconstructing success from a re-read of engine.limit.

    func testRevert_restoreSetFails_doesNotClaimRestored() async {
        // Climb verified to 100, full → revert; the pre-revert Get is intact (100) but the RESTORE Set
        // itself fails (shortcut missing). The honest note must NOT claim the limit was restored, and must
        // tell the user to set it manually. (RED today: revert finishes "limit restored to N%" regardless.)
        let (c, engine, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100),    // topUp Set 100 (verified)
                     getOutcome(100),                  // pre-revert Get → intact 100
                     .init(.missingShortcut)])         // restore Set 80 FAILS → .issueFailed
        await c.topUp()
        reading.soc = 100
        await c.evaluate()                             // full → revert → restore Set fails
        XCTAssertEqual(c.phase, .revertPending, "a failed restore is retried, not dropped")
        XCTAssertNotNil(store.load(), "the record survives for the retry")
        XCTAssertFalse(c.note?.contains("restored") ?? true,
                       "a failed restore must NOT claim the limit was restored: \(c.note ?? "nil")")
        XCTAssertEqual(c.note, "Top Up: couldn't set your limit back to 80% yet — trying again.")
        XCTAssertEqual(engine.limit, .known(100), "the failed restore did not change the limit")
    }

    // MARK: - a failed revert is retried (redman 2026-12-23: it gave up at once and left the limit at 100)

    private let tryingNote = "Top Up: couldn't set your limit back to 80% yet — trying again."
    private let manualNote = "Top Up: couldn't set your limit back to 80% — set it manually."

    /// A Top Up whose first restore has just failed.
    private func makeRevertPending()
    async -> (TopUpController, ChargeLimitEngine, MockShortcutRunner, NowBox, MemTopUpStore) {
        let (c, engine, mock, reading, now, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), .init(.missingShortcut)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        return (c, engine, mock, now, store)
    }
    private func restores(_ mock: MockShortcutRunner) -> Int {
        mock.invocationNames.filter { $0 == "Battery Limit 80" }.count
    }

    func testAFailedRevertIsRetriedAndLandsOnTheUsersLimit() async {
        let (c, engine, mock, now, store) = await makeRevertPending()
        XCTAssertEqual(store.load()?.revertAttempts, 1)
        XCTAssertFalse(c.canCancel, "Cancel stays climbing-only")
        now.t = now.t.addingTimeInterval(61)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up: limit restored to 80%")
        XCTAssertNil(store.load())
    }

    func testRetriesWaitTheInterval() async {
        let (c, _, mock, now, _) = await makeRevertPending()
        let calls = mock.invocationNames.count
        now.t = now.t.addingTimeInterval(30)
        await c.evaluate()
        XCTAssertEqual(mock.invocationNames.count, calls, "no Shortcut call inside the interval")
        XCTAssertEqual(c.phase, .revertPending)
    }

    func testThreeFailuresGiveUpWithTheManualNote() async {
        let (c, engine, mock, now, store) = await makeRevertPending()
        for attempt in 2...3 {
            XCTAssertEqual(c.phase, .revertPending, "before attempt \(attempt)")
            now.t = now.t.addingTimeInterval(61)
            mock.script([getOutcome(100), .init(.missingShortcut)])
            await c.evaluate()
        }
        XCTAssertEqual(restores(mock), 3)
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, manualNote)
        XCTAssertNil(store.load())
        XCTAssertEqual(engine.limit, .known(100))
        XCTAssertFalse(engine.topUpInProgress)
    }

    func testAManualSetDuringRevertPendingEndsTheRetriesAtOnce() async {
        let (c, engine, mock, _, store) = await makeRevertPending()
        mock.script([getOutcome(85)])
        await engine.sync(.wake)
        let calls = mock.invocationNames.count
        await c.evaluate()                              // no wait: the limit is the user's now
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
        XCTAssertEqual(mock.invocationNames.count, calls, "no further Shortcut call")
        XCTAssertNil(store.load())
        XCTAssertEqual(engine.limit, .known(85))
    }

    // MARK: - QA round 1, wave D (R-c): the idle suspended refusal never overwrites the give-up note

    func testASuspendedTopUpTapKeepsTheGiveUpNote() async {
        let (c, _, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100),
                     setOutcome(), getOutcome(90), setOutcome(), getOutcome(90)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.note, manualNote, "precondition: gave up")
        c.suspendAutomation()
        let outcome = await c.topUp()
        XCTAssertEqual(outcome, .couldNotStart, "still refused")
        XCTAssertEqual(c.note, manualNote, "the note that asks the user to set the limit stays")
        c.resumeAutomation()
        XCTAssertEqual(c.note, manualNote, "and an aborted uninstall does not clear it")
    }

    func testASuspendedTopUpTapStillReplacesAnyOtherNote() async {
        let (c, _, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.note, "Top Up: limit restored to 80%")
        c.suspendAutomation()
        _ = await c.topUp()
        XCTAssertEqual(c.note, "Top Up is off — Battery is being uninstalled.")
    }

    // MARK: - QA round 1, wave D (R-c): the engine's refusal names Cancel only while Cancel is offered

    func testTheEngineRefusalNamesCancelOnlyWhileClimbing() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        XCTAssertTrue(c.canCancel)
        _ = await engine.pause()
        XCTAssertEqual(engine.engineNote, "Pause is off during a Top Up — wait for it to finish, or cancel it.")
        // The launch window (a saved record, no climb yet) offers no Cancel.
        let (relaunched, engine2, _, _, _, _) = await make(baseline: 100, soc: 95, store: savedRecord())
        XCTAssertFalse(relaunched.canCancel)
        _ = await engine2.pause()
        XCTAssertEqual(engine2.engineNote, "Pause is off during a Top Up — wait for it to finish.")
    }

    func testRevertPendingKeepsPauseRefused() async {
        let (_, engine, _, _, _) = await makeRevertPending()
        XCTAssertTrue(engine.topUpInProgress)
        let p = await engine.pause()
        XCTAssertEqual(p, .busy)
        XCTAssertFalse(engine.isPaused)
    }

    func testARestoreThatReadsBack100IsRetried() async {
        let (c, _, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100),
                     setOutcome(), getOutcome(100), setOutcome(), getOutcome(100)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .revertPending)
        XCTAssertEqual(c.note, tryingNote)
        XCTAssertEqual(store.load()?.revertAttempts, 1)
    }

    func testARestoreThatReadsBackAnotherValueGivesUpAtOnce() async {
        let (c, _, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100),
                     setOutcome(), getOutcome(90), setOutcome(), getOutcome(90)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, manualNote)
        XCTAssertNil(store.load())
    }

    func testRevertPendingSurvivesRelaunch() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600),
                                             revertAttempts: 1))
        let (c, engine, mock, _, now, _) = await make(baseline: 100, soc: 95, store: store)
        mock.script([getOutcome(100)])
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .revertPending)
        XCTAssertEqual(c.note, tryingNote)
        XCTAssertTrue(engine.topUpInProgress)
        now.t = now.t.addingTimeInterval(61)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertEqual(c.phase, .idle)
    }

    func testTheAttemptCountCarriesOverARelaunch() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600),
                                             revertAttempts: 2))
        let (c, _, mock, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        mock.script([getOutcome(100), getOutcome(100), .init(.missingShortcut)])
        await c.resumeOnLaunch()
        await c.evaluate()                              // the first retry after a relaunch does not wait
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, manualNote)
        XCTAssertNil(store.load())
    }

    func testAnUnknownLimitDuringRevertPendingKeepsWaitingThenRetries() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600),
                                             revertAttempts: 1))
        let (c, engine, mock, _, now, _) = await make(baseline: 100, soc: 95, store: store)
        mock.script([getOutcome(100), .init(.missingShortcut), .init(.missingShortcut)])
        await c.resumeOnLaunch()
        await c.evaluate()                              // first retry fails: Get and Set unavailable
        XCTAssertEqual(c.phase, .revertPending)
        XCTAssertEqual(engine.limit, .unknown, "no custody and no Get")
        let calls = mock.invocationNames.count
        now.t = now.t.addingTimeInterval(30)
        await c.evaluate()
        XCTAssertEqual(c.phase, .revertPending, "unknown is not a change")
        XCTAssertEqual(mock.invocationNames.count, calls)
        XCTAssertNotNil(store.load())
        now.t = now.t.addingTimeInterval(31)
        mock.script([.init(.missingShortcut), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertEqual(c.phase, .idle)
    }

    /// Holds the first call until released, so a tick can land inside the launch read.
    @MainActor final class GatedRunner: ShortcutRunning {
        private let inner: MockShortcutRunner
        private var held: CheckedContinuation<Void, Never>?
        private var gated = true
        init(_ inner: MockShortcutRunner) { self.inner = inner }
        var isHolding: Bool { held != nil }
        func release() { held?.resume(); held = nil }
        func run(name: String, outputPath: String?) async -> ShortcutRunOutcome {
            if gated { gated = false; await withCheckedContinuation { held = $0 } }
            return await inner.run(name: name, outputPath: outputPath)
        }
        func list() async -> ShortcutRunOutcome { await inner.list() }
    }

    func testATickDuringTheLaunchReadDoesNotClearTheRecord() async {
        for (attempts, landed) in [(0, TopUpController.Phase.climbing), (1, .revertPending)] {
            let mock = MockShortcutRunner([getOutcome(100)])
            let runner = GatedRunner(mock)
            let engine = ChargeLimitEngine(runner: runner, captureStore: MockPauseCaptureStore(),
                                           custodyStore: MockLastSetCustodyStore(),
                                           clock: MockMonotonicClock(box: MockClockBox(0)))
            let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600),
                                                 revertAttempts: attempts))
            let c = controller(engine, store: store)
            let launch = Task { await c.resumeOnLaunch() }
            while !runner.isHolding { await Task.yield() }
            XCTAssertEqual(engine.limit, .unknown)
            await c.evaluate()                          // the tick
            XCTAssertNotNil(store.load(), "attempts \(attempts)")
            XCTAssertNotEqual(c.phase, .idle, "attempts \(attempts)")
            XCTAssertEqual(mock.invocationNames, [], "the tick issued nothing")
            runner.release()
            await launch.value
            XCTAssertEqual(c.phase, landed)
            XCTAssertNotNil(store.load())
        }
    }

    func testCancelDuringTheLaunchReadKeepsItsNote() async {
        // The held launch read reaches the mock only on release, so the Cancel's three calls go first.
        let mock = MockShortcutRunner([getOutcome(100), setOutcome(), getOutcome(80), getOutcome(80)])
        let runner = GatedRunner(mock)
        let engine = ChargeLimitEngine(runner: runner, captureStore: MockPauseCaptureStore(),
                                       custodyStore: MockLastSetCustodyStore(),
                                       clock: MockMonotonicClock(box: MockClockBox(0)))
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600)))
        let c = controller(engine, store: store)
        let launch = Task { await c.resumeOnLaunch() }
        while !runner.isHolding { await Task.yield() }
        await c.cancel()
        XCTAssertEqual(c.note, "Top Up cancelled. Limit restored.")
        runner.release()
        await launch.value
        XCTAssertEqual(c.note, "Top Up cancelled. Limit restored.")
        XCTAssertEqual(store.clears, 1)
        XCTAssertEqual(c.phase, .idle)
    }

    func testARetryThatLandsKeepsTheOriginalReason() async {
        let (c, _, mock, _, now, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), .init(.missingShortcut)])
        await c.topUp()
        await c.cancel()
        XCTAssertEqual(store.load()?.revertReason, "Top Up cancelled. Limit restored.")
        now.t = now.t.addingTimeInterval(61)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(c.note, "Top Up cancelled. Limit restored.")
    }

    func testTheReasonSurvivesARelaunch() async {
        let reason = "Top Up ended — unplugged. Limit restored."
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(-3600),
                                             revertAttempts: 1, revertReason: reason))
        let (c, _, mock, _, _, _) = await make(baseline: 100, soc: 95, store: store)
        mock.script([getOutcome(100), getOutcome(100), setOutcome(), getOutcome(80)])
        await c.resumeOnLaunch()
        await c.evaluate()
        XCTAssertEqual(c.note, reason)
    }

    func testAnOldRecordWithoutRevertAttemptsStillDecodes() throws {
        let json = Data(#"{"capturedLimit":80,"startedAt":700000000}"#.utf8)
        let s = try JSONDecoder().decode(TopUpState.self, from: json)
        XCTAssertEqual(s.revertAttempts, 0)
        XCTAssertNil(s.revertReason)
    }

    func testRevert_restoreReadBackUnavailable_carriesUnconfirmedCaveat() async {
        // VERIFIED pre-revert Get (100) but the RESTORE Set's own read-back is unavailable → the restore
        // outcome is .appliedUnconfirmed, which is now the authoritative verified-vs-unconfirmed signal.
        // (RED today: the caveat is driven by the pre-revert syncProblem, which is nil here → no caveat.)
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100),    // topUp Set 100 (verified)
                     getOutcome(100),                  // pre-revert Get → VERIFIED 100 (syncProblem nil)
                     setOutcome(),                     // restore Set 80 succeeds
                     .init(.missingShortcut)])         // restore read-verify Get unavailable → .appliedUnconfirmed
        await c.topUp()
        reading.soc = 100
        await c.evaluate()                             // full → revert
        XCTAssertEqual(engine.limit, .known(80), "the as-set restore value is adopted")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertTrue(c.note?.contains("read-back unavailable") ?? false,
                      "the .appliedUnconfirmed restore carries the read-back caveat: \(c.note ?? "nil")")
    }

    func testStart_setFailsWhenAlreadyAt100_abortsHonestly() async {
        // Limit already 100; the Set 100 FAILS. The old engine.limit == .known(100) re-read wrongly sees
        // "100, good" and climbs; gating on outcome.didWrite honestly aborts. (RED today → .climbing.)
        let (c, _, mock, _, _, _) = await make(baseline: 100, soc: 90)
        mock.script([.init(.missingShortcut)])         // Set 100 FAILS → .issueFailed, didWrite false
        let start = await c.topUp()
        XCTAssertEqual(start, .couldNotStart, "a failed start reports couldNotStart")
        XCTAssertEqual(c.phase, .idle, "a failed start aborts even when the limit was already 100")
        XCTAssertEqual(c.note, "Top Up couldn't start")
    }

    func testFullAtStart_nearNoOp() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 100, soc: 100)
        mock.script([setOutcome(), getOutcome(100),     // Set 100 (already 100)
                     getOutcome(100), setOutcome(), getOutcome(100)])   // revert restores 100
        await c.topUp()
        await c.evaluate()                              // already full → immediate revert to 100
        XCTAssertEqual(engine.limit, .known(100))
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up: limit restored to 100%")
    }
    // MARK: - QA round 1, T1: no Top Up while an uninstall holds the automation

    func testTopUpIsRefusedWhileSuspended() async {
        let (c, engine, mock, _, _, store) = await make(baseline: 80, soc: 90)
        c.suspendAutomation()
        let calls = mock.invocationNames.count
        let outcome = await c.topUp()
        XCTAssertEqual(outcome, .couldNotStart)
        XCTAssertEqual(c.note, "Top Up is off — Battery is being uninstalled.")
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(mock.invocationNames.count, calls, "no Set 100 that nothing would revert")
        XCTAssertEqual(engine.limit, .known(80))
        XCTAssertNil(store.load(), "no record written")
    }

    // MARK: - QA round 1, T2: a give-up is published for the notification observer

    func testAGiveUpIsPublished() async {
        let (c, _, mock, now, _) = await makeRevertPending()
        XCTAssertNil(c.lastRestoreGiveUp, "one failed restore is not a give-up")
        for _ in 2...3 {
            now.t = now.t.addingTimeInterval(61)
            mock.script([getOutcome(100), .init(.missingShortcut)])
            await c.evaluate()
        }
        XCTAssertEqual(c.note, manualNote)
        XCTAssertEqual(c.lastRestoreGiveUp, TopUpController.RestoreGiveUp(limit: 80, sequence: 1))
    }

    func testARestoreThatLandsPublishesNoGiveUp() async {
        let (c, _, mock, now, _) = await makeRevertPending()
        now.t = now.t.addingTimeInterval(61)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertNil(c.lastRestoreGiveUp)
    }

    // MARK: - QA round 1, T3: an unread power source is not an unplug

    func testAnUnknownPowerSourceDoesNotEndTheClimb() async {
        let (c, engine, mock, reading, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        reading.onAC = nil
        let calls = mock.invocationNames.count
        await c.evaluate()
        XCTAssertEqual(c.phase, .climbing, "unknown is not \"unplugged\"")
        XCTAssertNotEqual(c.note, "Top Up ended — unplugged. Limit restored.")
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .climbing, "nor is it \"on AC\": full needs a read AC")
        XCTAssertEqual(mock.invocationNames.count, calls, "no Shortcut call on an unread source")
        XCTAssertEqual(engine.limit, .known(100))
        XCTAssertEqual(store.load()?.capturedLimit, 80)

        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        reading.onAC = true
        await c.evaluate()
        XCTAssertEqual(engine.limit, .known(80), "a read AC at full reverts as before")
    }

    // MARK: - QA round 1, T4: a clock set back does not stretch the 12 h TTL

    func testAClockSetBackRestartsTheTTLFromNow() async {
        let (c, engine, mock, _, now, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        now.t = base.addingTimeInterval(-5 * 3600)          // the clock goes back 5 h
        await c.evaluate()
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertEqual(store.load()?.startedAt, now.t, "a negative age reads as \"just started\", and is saved")

        now.t = now.t.addingTimeInterval(TopUpController.ttl + 1)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(c.note, "Top Up timed out — restoring your limit.")
        XCTAssertEqual(engine.limit, .known(80))
    }

    func testARecordFromTheFutureRestartsTheTTLAtLaunch() async {
        let store = MemTopUpStore(TopUpState(capturedLimit: 80, startedAt: base.addingTimeInterval(5 * 3600)))
        let (c, engine, mock, _, now, _) = await make(baseline: 100, soc: 95, store: store, now: base)
        mock.script([getOutcome(100)])
        await c.resumeOnLaunch()
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertEqual(store.load()?.startedAt, base)

        now.t = base.addingTimeInterval(TopUpController.ttl + 1)
        mock.script([getOutcome(100), setOutcome(), getOutcome(80)])
        await c.evaluate()
        XCTAssertEqual(c.note, "Top Up timed out — restoring your limit.")
        XCTAssertEqual(engine.limit, .known(80))
    }

    func testAForwardStepIsNotShortenedBeyondTheTTL() async {
        let (c, _, mock, _, now, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        now.t = base.addingTimeInterval(TopUpController.ttl - 60)
        let calls = mock.invocationNames.count
        await c.evaluate()
        XCTAssertEqual(c.phase, .climbing, "under 12 h on the wall clock still climbs")
        XCTAssertEqual(mock.invocationNames.count, calls)
    }
    // MARK: - QA round 1: a suspend during the retry's read returns to .revertPending

    /// Holds call number `holdAt` (1-based) until released.
    @MainActor final class HoldNthRunner: ShortcutRunning {
        private let inner: MockShortcutRunner
        private let holdAt: Int
        private var count = 0
        private var held: CheckedContinuation<Void, Never>?
        init(_ inner: MockShortcutRunner, holdAt: Int) { self.inner = inner; self.holdAt = holdAt }
        var isHolding: Bool { held != nil }
        func release() { held?.resume(); held = nil }
        func run(name: String, outputPath: String?) async -> ShortcutRunOutcome {
            count += 1
            if count == holdAt { await withCheckedContinuation { held = $0 } }
            return await inner.run(name: name, outputPath: outputPath)
        }
        func list() async -> ShortcutRunOutcome { await inner.list() }
    }

    func testASuspendDuringTheRetrysReadReturnsToRevertPending() async {
        let mock = MockShortcutRunner([getOutcome(80),                               // 1 launch read
                                       setOutcome(), getOutcome(100),                // 2-3 Set 100
                                       getOutcome(100), .init(.missingShortcut),     // 4-5 restore fails
                                       getOutcome(100)])                             // 6 the retry's read (held)
        let runner = HoldNthRunner(mock, holdAt: 6)
        let engine = ChargeLimitEngine(runner: runner, captureStore: MockPauseCaptureStore(),
                                       custodyStore: MockLastSetCustodyStore(),
                                       clock: MockMonotonicClock(box: MockClockBox(0)))
        await engine.sync(.popoverOpen)
        let reading = ReadingBox(soc: 90, onAC: true)
        let nowBox = NowBox(base)
        let store = MemTopUpStore()
        let c = TopUpController(engine: engine,
                                reading: { TopUpController.Reading(soc: reading.soc, onAC: reading.onAC) },
                                store: store, now: { nowBox.t })
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .revertPending, "precondition: the first restore failed")

        nowBox.t = nowBox.t.addingTimeInterval(61)
        let retry = Task { await c.evaluate() }
        while !runner.isHolding { await Task.yield() }
        XCTAssertEqual(c.phase, .reverting, "inside the retry's pre-revert read")
        c.suspendAutomation()
        runner.release()
        await retry.value

        XCTAssertEqual(c.phase, .revertPending, "back where it was — not .climbing")
        XCTAssertEqual(mock.invocationNames.filter { $0 == "Battery Limit 80" }.count, 1, "no restore Set while suspended")
        XCTAssertEqual(store.load()?.revertAttempts, 1, "the record is kept")
        XCTAssertTrue(engine.topUpInProgress)
    }

    // MARK: - QA round 1, F3: the notes of an uninstall suspension

    func testResumingAnAbortedUninstallClearsTheRefusalNote() async {
        let (c, _, _, _, _, _) = await make(baseline: 80, soc: 90)
        c.suspendAutomation()
        await c.topUp()
        XCTAssertNotNil(c.note, "precondition: refused with a note")
        c.resumeAutomation()
        XCTAssertNil(c.note)
    }

    // MARK: - QA round 2, C3: a refusal never overwrites the note of an owed restore

    func testATopUpWhileSuspendedKeepsTheOwedRestoreNote() async {
        let (c, _, mock, _, _) = await makeRevertPending()
        c.suspendAutomation()
        let calls = mock.invocationNames.count
        let outcome = await c.topUp()
        XCTAssertEqual(outcome, .alreadyInProgress)
        XCTAssertEqual(c.note, tryingNote)
        XCTAssertEqual(mock.invocationNames.count, calls)
        c.resumeAutomation()
        XCTAssertEqual(c.note, tryingNote, "the restore is still owed, so the note stays")
    }

    func testCancelWhileSuspendedSaysWhyAndResumeClearsIt() async {
        let (c, _, mock, _, _, store) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        c.suspendAutomation()
        let calls = mock.invocationNames.count
        await c.cancel()
        XCTAssertEqual(c.note, "Top Up can't be cancelled while Battery is being uninstalled.")
        XCTAssertEqual(c.phase, .climbing)
        XCTAssertNotNil(store.load())
        XCTAssertEqual(mock.invocationNames.count, calls, "no Shortcut call")
        c.resumeAutomation()
        XCTAssertNil(c.note)
    }

    func testResumeKeepsANoteThatIsNotAboutTheSuspension() async {
        let (c, _, _, _, _, _) = await make(baseline: 80, soc: 90, paused: true)
        await c.topUp()
        let note = c.note
        XCTAssertNotNil(note)
        c.suspendAutomation()
        c.resumeAutomation()
        XCTAssertEqual(c.note, note)
    }

    // MARK: - QA round 1, Q2: no "Top Up complete" notice when the revert did not restore

    /// What `NotificationCoordinator.onTopUpPhase` reads at the reverting → idle edge. The coordinator is
    /// app-only, so its inputs are read here from the real controller and engine.
    private func completionNotice(_ engine: ChargeLimitEngine, _ reading: ReadingBox) -> NotificationEvent? {
        NotificationEvents.topUpComplete(source: engine.lastCommandSource,
                                         restoredLimit: engine.limit.knownValue,
                                         reachedFull: reading.onAC == true && (reading.soc ?? 0) >= 100)
    }

    func testAnExternalChangeFoundByARetrysReadPostsNoCompletionNotice() async {
        let (c, engine, mock, reading, now, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100), .init(.missingShortcut)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(engine.lastCommandSource, .topUp, "precondition: the failed restore tagged the source")
        now.t = now.t.addingTimeInterval(61)
        mock.script([getOutcome(85)])
        await c.evaluate()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertEqual(c.note, "Top Up ended — the limit was changed.")
        XCTAssertEqual(engine.limit, .known(85))
        XCTAssertNil(completionNotice(engine, reading))
    }

    func testAGiveUpOnAnotherReadBackValuePostsNoCompletionNotice() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100), getOutcome(100),
                     setOutcome(), getOutcome(85), setOutcome(), getOutcome(85)])
        await c.topUp()
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .idle)
        XCTAssertNotNil(c.lastRestoreGiveUp)
        XCTAssertEqual(engine.limit, .known(85))
        XCTAssertNil(completionNotice(engine, reading))
    }

    // Wave D fix round 1 (review M-8): a standing refusal is re-worded when Cancel comes and when it goes.
    func testAStandingRefusalGainsOrCancelItWhenTheClimbStarts() async {
        let (c, engine, mock, _, _, _) = await make(baseline: 100, soc: 95, store: savedRecord())
        _ = await engine.pause()
        XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUpNoCancel, "launch window: no Cancel")
        mock.script([getOutcome(100)])
        await c.resumeOnLaunch()
        XCTAssertTrue(c.canCancel)
        XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUp,
                       "the same note, now naming the Cancel the climb offers")
    }

    func testARefusalWhileTheLimitIsSetBackDoesNotOfferCancel() async {
        let (c, engine, mock, reading, _, _) = await make(baseline: 80, soc: 90)
        mock.script([setOutcome(), getOutcome(100)])
        await c.topUp()
        _ = await engine.pause()
        XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUp)
        mock.script([getOutcome(100), .init(.missingShortcut)])
        reading.soc = 100
        await c.evaluate()
        XCTAssertEqual(c.phase, .revertPending)
        XCTAssertFalse(c.canCancel)
        _ = await engine.pause()
        XCTAssertEqual(engine.engineNote, ChargeStatusStrings.pauseRefusedDuringTopUpNoCancel,
                       "Cancel is gone while the limit is set back, so the refusal no longer offers it")
    }
}
