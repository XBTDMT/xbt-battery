import Foundation
import Shared   // BatteryAppIDs (the helper's state folder name)

// 5.5 Cut 2 — the ordered uninstall teardown (app-side only). The privileged helper is SMC-DEAD /
// Process-only, so "clean uninstall" is: RESTORE the three things the app can change from their
// as-shipped defaults (the charge limit, the Energy Mode, the sleep/wake schedule) BEFORE
// dismantling anything, then unregister the daemon + login item and drop the app's own residue.
// The order is a safety invariant: never tear down around an unrestored limit (RISK-1), and the two
// helper-driven restores (energy, schedule) need the daemon ALIVE, so they MUST precede any
// unregister. Any failure in the three restores ABORTS the remainder — the app stays fully installed
// and says why. One explicit exception (QA round 1, wave D, R-a): when the helper preflight stopped the run
// before anything changed, a second click ("Uninstall anyway") restores the limit, skips the two helper
// steps and tears down, listing what it left as it is. The teardown steps (4–6) are best-effort: each records its own status but never aborts
// the ones after it (by the time they run the machine is already in a safe, restored state).
//
// SCOPE, stated honestly: every guarantee above holds ONLY on the Settings → Uninstall path. Drag the
// app to the Trash (or `rm -rf build/`, which is how the live bundle disappears on the dev machine)
// and nothing in this file runs — and it can never run later, because the daemon's BundleProgram
// points at a binary INSIDE the app bundle (`launchctl print` shows the job as submitted by smd with a
// bundle-relative program; there is no /Library/LaunchDaemons plist), so a deleted bundle leaves an
// unlaunchable job. Restore logic can therefore never live in the helper "for later" — it has no
// later. What survives that path is documented in the completed panel's manual-residue checklist and
// in RELEASING.md §9.
//
// This file is host-app-free (pure logic + seam protocols; no SwiftUI, no engine imports) so it
// compiles into the test target. The LIVE seam conformances (which drive the real @MainActor engines)
// and the SwiftUI surface live in the app-only wiring (BatteryApp.swift).

// MARK: - seams (the automation quiesce, the three restores + the app-residue removal)
//
// @MainActor because each wraps a @MainActor engine (ChargeLimitEngine / EnergyModeController /
// SleepWakeScheduleController). The daemon + login-item unregisters reuse the EXISTING nonisolated
// seams DaemonService and LoginItemServicing (the coordinator calls their synchronous throwing
// unregister() directly, matching the spec's "DaemonService (exists) / login item (exists)").

/// Stop everything that changes the charge limit or the Energy Mode on its own (the schedule, Top Up,
/// auto Energy Mode), so none of it can undo a restore. `quiesce` returns once no Energy Mode set of
/// the automation's is in flight; `resume` starts it all again after an abort.
@MainActor protocol AutomationQuiescing: AnyObject {
    func quiesce() async
    func resume()
}

/// Restore the charge limit to 100% via ChargeLimitEngine.userSetLimit(100, source: .user). `.user`
/// custody is deliberate — it satisfies `isExplicitUserOrIntent`, so the scheduler will not fight the
/// restore. `waitUntilIdle` backs the one `.busy` retry (wait for `commandInFlight` to clear).
/// `currentLimit` is a fresh read, nil when unknown.
///
/// `restoreIsUnneeded` (QA round 1, U3) is true only when two things are KNOWN: the app has never
/// written a limit (no last-set custody, and the custody record read cleanly), and charge-control setup
/// is known not to be in place (the Set shortcuts are missing). Monitoring-only installs then skip
/// step 1 instead of aborting on a "Repair the shortcut" for a limit the app never changed. Anything
/// unread or undetermined answers false, so the restore runs as before.
@MainActor protocol LimitRestoring: AnyObject {
    func restoreFullLimit() async -> CommandOutcome
    func waitUntilIdle() async
    func currentLimit() async -> Int?
    func restoreIsUnneeded() -> Bool
    /// The custody half of `restoreIsUnneeded` alone: still no app-written limit, and no unreadable one.
    func custodyStillAbsent() -> Bool
}

/// Restore Energy Mode to Automatic (on all power sources) via EnergyModeController.setMode. Returns
/// true iff the helper confirmed the set. Requires the daemon alive → runs before any unregister.
@MainActor protocol EnergyRestoring: AnyObject {
    func restoreAutomatic() async -> Bool
}

/// Clear the repeating sleep/wake schedule (all-disabled → `pmset repeat cancel`, verified against the
/// helper's fixed argv builder). Idempotent when no schedule exists. Returns true iff it succeeded.
@MainActor protocol ScheduleClearing: AnyObject {
    func clearRepeatingSchedule() async -> Bool
}

/// QA round 1, U2: one bounded round trip to the energy helper. True only when the helper answered.
/// Steps 2 and 3 need it alive; asking before step 1 stops an uninstall that would set 100 and then
/// abort at step 2 with nothing else done.
@MainActor protocol HelperPreflighting: AnyObject {
    func helperAnswers() async -> Bool
}

/// Remove the app's OWN residue: its UserDefaults domain and the user-Library Application Support dir
/// it created. NOT the root-owned /Library state dir (that is the residue script's job — it needs sudo).
@MainActor protocol AppResidueRemoving: AnyObject {
    func removeAppResidue()
}

// MARK: - coordinator

@MainActor
final class UninstallCoordinator: ObservableObject {

    /// `.skipped` (QA round 1, wave D, R-b): the step had nothing to do (the limit step when the app never set a
    /// limit) or could not run on the "Uninstall anyway" route — shown with its own mark and the word, never ✓.
    enum StepStatus: Equatable {
        case pending, running, done, skipped, failed(String)

        /// The word the panel prints beside a step's title; nil where the mark says it all.
        var word: String? { self == .skipped ? "skipped" : nil }
    }

    struct Step: Identifiable, Equatable {
        let id: Int            // 1-based step number
        let title: String
        var status: StepStatus
    }

    enum Terminal: Equatable {
        case notStarted
        case running
        case aborted(step: Int, reason: String)   // a failure in one of the three restores (steps 1–3)
        case completed                            // reached the terminal panel (steps 4–6 may carry per-step failures)
    }

    /// The six runnable steps, in strict order. (Step 7 in the spec — the terminal panel — is the
    /// `.completed` state's UI, not a runnable step.)
    static let stepTitles = [
        "Restore charge limit to 100%",
        "Restore Energy Mode to Automatic",
        "Clear the sleep/wake schedule",
        "Unregister the energy helper",
        "Remove the login item",
        "Remove app preferences & data",
    ]

    /// Step 1's title on a Mac that positively has no battery, where the limit step is skipped: it does not name a
    /// charge limit the Mac never had (#35 follow-up, VM turn 2 N3).
    static let noBatteryLimitTitle = "No charge limit on this Mac"

    // MARK: - manual-residue checklist copy (rendered by the completed panel)
    //
    // The panel's item 1. It lives HERE rather than inline in the view because it is uninstall-domain
    // knowledge, not view styling: `pmset repeat` is a SINGLE machine-wide slot with no System Settings
    // page anywhere, so unlike the charge limit / Energy Mode / Power Nap it cannot be discovered or
    // undone by a user poking around Settings — the only way to see it is `pmset -g sched`. Step 3
    // clears it on THIS path; the checklist exists for readers who will next drag the app to the Trash
    // (or `rm -rf build/`), where nothing in this file ever runs. Pinned by a test so the copy and the
    // command cannot drift apart.

    /// The `pmset` incantation that reveals a repeating schedule (there is no GUI for it).
    static let repeatingScheduleInspectCommand = "pmset -g sched"

    /// The recovery command that clears it. Root-only, and it clears the ENTIRE repeating slot.
    static let repeatingScheduleRecoveryCommand = "sudo pmset repeat cancel"

    /// Item 1 of the completed panel's manual-residue checklist.
    static let repeatingScheduleResidueNotice =
        "Check for a repeating sleep/wake schedule. Battery's schedule is programmed into pmset, which has one machine-wide slot and no System Settings page — if Battery is removed without this uninstall running, the schedule keeps waking or sleeping your Mac and nothing will show it to you. Run \(repeatingScheduleInspectCommand); if a repeating event is listed and you don't want it, clear it with:"

    // Wave E (VM live test 2026-12-24, F10): the per-step failures in plain words (the system text goes to the log).
    static let helperUnregisterFailedReason = "Battery couldn’t unregister its energy helper. Removing the app stops the helper from running, but it doesn’t undo settings — finish the steps below."
    static let loginItemRemoveFailedReason = "Battery couldn’t remove its login item. After you delete Battery, check System Settings → General → Login Items & Extensions and remove it there if it’s still listed."

    // Wave E, F10: the finished panel's headline — green only when every step finished or had nothing to do.
    static let completedHeadline = "Ready to remove Battery"
    static let partlyDoneHeadline = "Partly done — a few steps need you"

    /// Wave E, F10: true when the run reached the panel with a step failed, or with something "Uninstall anyway" could
    /// not restore — the panel then has no green headline.
    var completedPartly: Bool {
        guard terminal == .completed else { return false }
        return !notRestored.isEmpty
            || steps.contains { if case .failed = $0.status { return true } else { return false } }
    }

    // Wave E, F10: the by-hand helper-folder step, in words an installed user can follow (no repo script path).
    static let rootStateDirectory = "/Library/Application Support/\(BatteryAppIDs.app)"
    static let helperFolderResidueNotice = "Remove the helper’s settings folder. macOS keeps it in a system folder that needs your password, so in Terminal run:"
    static var helperFolderRemoveCommand: String { "sudo rm -rf \"\(rootStateDirectory)\"" }

    @Published private(set) var steps: [Step]
    @Published private(set) var terminal: Terminal = .notStarted
    /// What the run could NOT restore, in plain words, for the completed panel (QA round 1, wave D, R-a). Empty on
    /// the normal route, which restores everything or stops.
    @Published private(set) var notRestored: [String] = []

    // QA round 1, wave D, R-a (ruled by the owner 2026-12-24, "Take all recommendations"): the explicit second click
    // after the helper preflight stopped the run.
    static let uninstallAnywayTitle = "Uninstall anyway"
    // Fix round 1 (review M-2): the caption claims a Set only "if Battery changed it" (the limit step may skip), and
    // the Energy Mode line does not suppose the user was the one who changed it (the app's auto mode can be).
    static let uninstallAnywayCaption = "Removes Battery without its energy helper. The charge limit still goes back to 100% if Battery changed it, but Energy Mode and the sleep/wake schedule stay as they are now."
    static let energyNotRestored = "Energy Mode is left as it is — set it in System Settings → Battery if you want it changed."
    static let scheduleNotRestored = "The sleep/wake schedule was left as it is. Item 1 below shows how to check for it and clear it."

    private let automation: any AutomationQuiescing
    private let limit: any LimitRestoring
    private let energy: any EnergyRestoring
    private let schedule: any ScheduleClearing
    private let primaryDaemon: any DaemonService
    private let legacyDaemon: any DaemonService
    private let loginItem: any LoginItemServicing
    private let residue: any AppResidueRemoving
    private let helper: any HelperPreflighting
    /// Wave E, F9: the app's registration verdict (`HelperHealthModel.registration`); nil when unknown.
    private let helperState: @MainActor () -> HelperUIState?
    /// Wave E, F10: where the technical error text goes (the screen gets plain words).
    private let log: (String) -> Void
    /// #35 follow-up (VM turn 2 N3): true only on a Mac that positively has no battery (`hasNoBattery`).
    private let noBattery: @MainActor () -> Bool

    init(automation: any AutomationQuiescing,
         limit: any LimitRestoring,
         energy: any EnergyRestoring,
         schedule: any ScheduleClearing,
         primaryDaemon: any DaemonService,
         legacyDaemon: any DaemonService,
         loginItem: any LoginItemServicing,
         residue: any AppResidueRemoving,
         helper: any HelperPreflighting,
         helperState: @escaping @MainActor () -> HelperUIState? = { nil },
         noBattery: @escaping @MainActor () -> Bool = { false },
         log: @escaping (String) -> Void = { NSLog("battery_app: uninstall: %@", $0) }) {
        self.noBattery = noBattery
        self.helper = helper
        self.helperState = helperState
        self.log = log
        self.automation = automation
        self.limit = limit
        self.energy = energy
        self.schedule = schedule
        self.primaryDaemon = primaryDaemon
        self.legacyDaemon = legacyDaemon
        self.loginItem = loginItem
        self.residue = residue
        self.steps = Self.freshSteps()
    }

    private func set(_ step: Int, _ status: StepStatus) { steps[step - 1].status = status }

    /// Set 100, with one retry after a `.busy`. True when the Set landed.
    private func restoreLimit() async -> Bool {
        var outcome = await limit.restoreFullLimit()
        if outcome == .busy {
            await limit.waitUntilIdle()
            outcome = await limit.restoreFullLimit()
        }
        return outcome.didWrite
    }

    private func abortOnLimit() {
        let reason = "Couldn’t restore the charge limit to 100%. Repair the “Battery Limit 100” shortcut (or set 100% manually in Shortcuts), then try again."
        set(1, .failed(reason))
        automation.resume()
        terminal = .aborted(step: 1, reason: reason)
    }

    // QA round 1, U2 — copy ruled by the owner 2026-12-24 ("Take all recommendations").
    static let helperNotEnabledReason = "Battery’s energy helper isn’t turned on, so Energy Mode and the sleep/wake schedule can’t be restored. Nothing was changed. Allow Battery in System Settings → General → Login Items & Extensions, then try again."
    static let helperNotAnsweringReason = "Battery’s energy helper isn’t answering, so Energy Mode and the sleep/wake schedule can’t be restored. Nothing was changed. Quit and reopen Battery, then try again."
    // Wave E (VM live test 2026-12-24, F9): the stop names the ACTUAL cause. A copy that is not the installed one never
    // runs its helper, so "Allow Battery in Login Items" cannot help it; nor can it help a copy whose helper is not
    // signed to run, or a stuck registration.
    static let helperUntrustedCopyReason = "This isn’t the installed copy of Battery, so its energy helper is off and Energy Mode and the sleep/wake schedule can’t be restored. Nothing was changed. Open Battery from Applications and uninstall from there."
    static let helperSignatureReason = "This copy of Battery can’t run its energy helper, so Energy Mode and the sleep/wake schedule can’t be restored. Nothing was changed. Reinstall Battery, then try again."
    static let helperStuckReason = "Battery’s energy helper is stuck, so Energy Mode and the sleep/wake schedule can’t be restored. Nothing was changed. Restart your Mac, open Battery again, then try again."

    /// Every reason the helper preflight can stop on — each one changed nothing, so each offers "Uninstall anyway".
    static let helperPreflightReasons: Set<String> = [helperNotEnabledReason, helperNotAnsweringReason,
                                                      helperUntrustedCopyReason, helperSignatureReason,
                                                      helperStuckReason]

    /// Wave E, F9: the stop for a helper that is not enabled, by the app's registration verdict (nil = unknown →
    /// the approval route, as before).
    static func notEnabledReason(for state: HelperUIState?) -> String {
        switch state {
        case .untrustedLocation?: return helperUntrustedCopyReason
        case .signatureMismatch?: return helperSignatureReason
        case .needsManualReset?:  return helperStuckReason
        case .enabled?, .requiresApproval?, .notRegistered?, .notFound?, nil: return helperNotEnabledReason
        }
    }

    /// The helper must be enabled AND answer before anything is set. Returns the abort reason, or nil.
    /// The abort is filed on step 2, the first step that needs the helper; step 1 stays pending because
    /// nothing was set.
    private func helperPreflightProblem() async -> String? {
        // Wave E, F9: a copy the app knows cannot run its helper says why, even if a registration from another
        // copy reads enabled — that copy's helper is not this one's to drive.
        let state = helperState()
        if let state, [.untrustedLocation, .signatureMismatch, .needsManualReset].contains(state) {
            return Self.notEnabledReason(for: state)
        }
        guard primaryDaemon.statusValue == .enabled else { return Self.notEnabledReason(for: state) }
        guard await helper.helperAnswers() else { return Self.helperNotAnsweringReason }
        return nil
    }

    /// True after the helper preflight stopped the run (nothing was changed): the panel then offers
    /// `runAnyway()` as an explicit second click. Any other stop — a restore that failed — offers nothing.
    var canUninstallAnyway: Bool {
        guard case .aborted(step: 2, let reason) = terminal else { return false }
        return Self.helperPreflightReasons.contains(reason)
    }

    /// Fix round 1 (review I-1): every stop says "then try again", and nothing was torn down — the panel offers
    /// "Try again", which puts the flow back to its start so `run()` works again. A finished run is never reset.
    var canTryAgain: Bool {
        if case .aborted = terminal { return true }
        return false
    }

    /// Wave E (VM live test 2026-12-24, F9): the reason shown UNDER a step. The step that stopped the run carries the
    /// same sentence the stop panel shows, so it is left to the panel — the paragraph appears once, not twice.
    func shownReason(for step: Step) -> String? {
        guard case .failed(let reason) = step.status else { return nil }
        if case .aborted(step: step.id, reason: reason) = terminal { return nil }
        return reason
    }

    /// Back to the start after a stop (see `canTryAgain`); a no-op otherwise.
    func tryAgain() {
        guard canTryAgain else { return }
        steps = Self.freshSteps()
        notRestored = []
        terminal = .notStarted
    }

    private static func freshSteps() -> [Step] {
        stepTitles.enumerated().map { Step(id: $0.offset + 1, title: $0.element, status: .pending) }
    }

    /// Execute the strict-order teardown. Idempotent: a second call after it has started/finished is a
    /// no-op (we never re-run a teardown); after a stop, `tryAgain()` first.
    func run() async {
        guard terminal == .notStarted else { return }
        terminal = .running

        // Before any restore, so nothing puts a lower limit or a mode back after it. Not a visible step.
        // Every abort below resumes it (the app stays installed); a completed run leaves it stopped.
        await automation.quiesce()

        // PREFLIGHT (QA round 1, U2) — before any Set. Steps 2 and 3 need the helper; without it the
        // run used to set 100 and then stop at step 2. Not a visible step.
        if let reason = await helperPreflightProblem() {
            set(2, .failed(reason))
            automation.resume()
            terminal = .aborted(step: 2, reason: reason)
            return
        }
        await fullRoute()
    }

    /// Steps 1–6 with the helper known to answer (after the preflight).
    private func fullRoute() async {
        guard let restoreSkipped = await limitStep() else { return }

        // 2. RESTORE ENERGY MODE → Automatic. Needs the daemon ALIVE, so it precedes any unregister.
        set(2, .running)
        guard await energy.restoreAutomatic() else {
            let reason = "Couldn’t restore Energy Mode to Automatic. The energy helper must be running — keep the app installed and try again."
            set(2, .failed(reason))
            automation.resume()
            terminal = .aborted(step: 2, reason: reason)
            return
        }
        set(2, .done)

        // 3. CLEAR SLEEP/WAKE SCHEDULE → all-disabled = pmset repeat cancel. Also helper-driven → alive.
        set(3, .running)
        guard await schedule.clearRepeatingSchedule() else {
            let reason = "Couldn’t clear the sleep/wake schedule. The energy helper must be running — keep the app installed and try again."
            set(3, .failed(reason))
            automation.resume()
            terminal = .aborted(step: 3, reason: reason)
            return
        }
        set(3, .done)

        guard await limitReRead(restoreSkipped: restoreSkipped) else { return }
        teardown()
    }

    /// QA round 1, wave D, R-a: the "Uninstall anyway" route, run only on an explicit second click after the helper
    /// preflight stopped `run()`. Fix round 1 (review I-1): it asks the helper again first — approved or answering
    /// since the stop, it takes the full route and restores everything. Still off, it does every step that does not
    /// need the helper — the limit (RISK-1 still holds: a limit that will not restore stops it, the app stays
    /// installed), then the teardown — and marks steps 2 and 3 skipped, listing in `notRestored` what was left.
    func runAnyway() async {
        guard canUninstallAnyway else { return }
        terminal = .running
        steps = Self.freshSteps()
        notRestored = []
        await automation.quiesce()

        if await helperPreflightProblem() == nil {
            await fullRoute()
            return
        }
        guard let restoreSkipped = await limitStep() else { return }
        set(2, .skipped)
        set(3, .skipped)
        guard await limitReRead(restoreSkipped: restoreSkipped) else { return }
        notRestored = [Self.energyNotRestored, Self.scheduleNotRestored]
        teardown()
    }

    /// 1. RESTORE CHARGE LIMIT → 100% as .user. Success family = didWrite (verified OR as-set); .busy → wait for the
    /// in-flight command to clear, retry ONCE; anything else → ABORT (RISK-1: never tear down around an unrestored
    /// limit) and return nil. Skipped (`.skipped`, wave D R-b) only when the app never set a limit and setup is known
    /// not to be in place (U3); the returned Bool is that answer.
    private func limitStep() async -> Bool? {
        set(1, .running)
        let restoreSkipped = limit.restoreIsUnneeded()
        if !restoreSkipped {
            guard await restoreLimit() else {
                abortOnLimit()
                return nil
            }
        }
        if restoreSkipped && noBattery() {
            steps[0] = Step(id: 1, title: Self.noBatteryLimitTitle, status: steps[0].status)
        }
        set(1, restoreSkipped ? .skipped : .done)
        return restoreSkipped
    }

    /// A manual Set, Pause, App Intent or outside shortcut may have lowered the limit since step 1. Read it again
    /// and restore once more before anything is torn down. Not a visible step. Step 1's answer is kept (the setup
    /// state is not judged twice in one run); only custody is checked again, so a Set that landed since brings the
    /// re-read back. False = aborted.
    private func limitReRead(restoreSkipped: Bool) async -> Bool {
        guard !(restoreSkipped && limit.custodyStillAbsent()), await limit.currentLimit() != 100 else { return true }
        guard await restoreLimit() else {
            abortOnLimit()
            return false
        }
        // Fix round 1 (review M-1): a step 1 that skipped is not "skipped" once this Set ran.
        set(1, .done)
        return true
    }

    /// Steps 4–6 and the terminal panel: best-effort, each records its own status, none aborts the next.
    private func teardown() {
        // 4. DAEMON UNREGISTER — primary, then a BEST-EFFORT legacy unregister whose errors are ignored
        //    (a stale/absent legacy registration is expected). A primary failure is recorded but does
        //    NOT abort: the restores in steps 1–3 already succeeded, so the machine is in a restored
        //    state, and removing the app stops the daemon PROCESS (its BundleProgram points inside the
        //    bundle, so a deleted bundle is an unlaunchable job). What deleting the app does NOT do is
        //    undo settings — that is exactly why steps 1–3 run first and why the completion checklist
        //    exists.
        set(4, .running)
        // Fix round 1 (review M-1): a helper that was never registered has nothing to unregister — "skipped", as
        // step 5 does for the login item. `.requiresApproval` IS registered and is still unregistered.
        let primaryRegistered = ![DaemonServiceStatus.notRegistered, .notFound].contains(primaryDaemon.statusValue)
        var primaryError: Error?
        if primaryRegistered {
            do { try primaryDaemon.unregister() } catch { primaryError = error }
        }
        try? legacyDaemon.unregister()
        if !primaryRegistered {
            set(4, .skipped)
        } else if let primaryError {
            // Wave E, F10: plain words on screen; the system's own text goes to the log.
            log("unregistering the energy helper failed: \(primaryError.localizedDescription)")
            set(4, .failed(Self.helperUnregisterFailedReason))
        } else {
            set(4, .done)
        }

        // 5. LOGIN-ITEM UNREGISTER. A not-registered state is not an error (the seam models it as a
        //    status, never a throw). A genuine failure is recorded but does NOT abort.
        // Wave E, F10: launch at login that was never on has nothing to remove — "skipped", not a failure (the VM's
        // never-registered item threw "Operation not permitted" and showed ⚠).
        set(5, .running)
        if [.notRegistered, .notFound].contains(loginItem.status) {
            set(5, .skipped)
        } else {
            do {
                try loginItem.unregister()
                set(5, .done)
            } catch {
                log("removing the login item failed: \(error.localizedDescription)")
                set(5, .failed(Self.loginItemRemoveFailedReason))
            }
        }

        // 6. APP-DOMAIN RESIDUE — prefs + the app's own user-Library dir (never the root state dir).
        set(6, .running)
        residue.removeAppResidue()
        set(6, .done)

        // 7. TERMINAL PANEL — reached whenever the three restores succeeded, or on the "Uninstall anyway" route
        //    once the limit did (steps 2–3 skipped, `notRestored` lists them). Steps 4–6 may still carry a
        //    per-step failure, surfaced in the panel.
        terminal = .completed
    }
}
