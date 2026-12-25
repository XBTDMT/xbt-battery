import Foundation
import Combine

/// Sprint 4.F (#8): one-shot Top Up — capture the current limit → Set 100 (user-sourced, so the
/// existing one-trigger schedule skip protects the climb) → watch for full via the display proxy →
/// pre-verified revert to the capture (source `.topUp`, which sets NO schedule skip). Every edge is
/// pre-decided in SPEC sec 1; this file is the state algebra. Revert rides the FULL existing Set
/// path (serialization, read-verify, confirm windows) — no bespoke plumbing.

/// Persisted active state for relaunch resilience (UserDefaults — app container, S-N6-clean).
struct TopUpState: Codable, Equatable {
    let capturedLimit: Int
    let startedAt: Date
    /// Restores that failed so far; 0 until one does. Persisted, so a relaunch carries the count on.
    var revertAttempts: Int = 0
    /// Why the failed restore was asked for, so a retry that lands can still say so.
    var revertReason: String? = nil
}

/// Redman sweep item 5 — the schema-tolerant decoder (the SWEEP H2 pattern, `PauseCapture`). Both
/// fields are required: the struct is unchanged since it was born (`6497d53`) and the synthesized
/// `encode` always wrote both. EVERY FIELD ADDED LATER must use `decodeIfPresent` with a default, or one
/// new field makes every in-flight Top Up unreadable on upgrade. Unknown keys are ignored.
extension TopUpState {
    enum CodingKeys: String, CodingKey { case capturedLimit, startedAt, revertAttempts, revertReason }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // ESSENTIAL — written by every version.
        self.capturedLimit = try c.decode(Int.self, forKey: .capturedLimit)
        self.startedAt = try c.decode(Date.self, forKey: .startedAt)
        // TOLERANT — EVERY FIELD ADDED LATER must be decoded with `decodeIfPresent` and a default.
        self.revertAttempts = try c.decodeIfPresent(Int.self, forKey: .revertAttempts) ?? 0
        self.revertReason = try c.decodeIfPresent(String.self, forKey: .revertReason)
    }
}

/// Redman sweep item 5: how the stored Top Up record READ. `try?` made "no Top Up in progress" and "a
/// Top Up record that will not decode" the same `nil` — and only `topUp()` ever writes this key, so
/// bytes under it are evidence a Top Up was running (the limit was raised to 100).
enum TopUpStateLoad: Equatable, Sendable {
    case none
    case state(TopUpState)
    case unreadable

    var state: TopUpState? { if case .state(let s) = self { return s } else { return nil } }
}

protocol TopUpStoring: Sendable {
    func load() -> TopUpState?
    func save(_ s: TopUpState)
    func clear()
    func loadDetailed() -> TopUpStateLoad
    /// MOVE unreadable stored bytes aside (never delete them). A no-op otherwise.
    func setAsideUnreadable()
}

extension TopUpStoring {
    /// Stores with no decode step cannot be unreadable.
    func loadDetailed() -> TopUpStateLoad { load().map { .state($0) } ?? .none }
    func setAsideUnreadable() {}
}

struct UserDefaultsTopUpStore: TopUpStoring {
    private static let key = "topUp.active.v1"

    /// Test seam ONLY — a named suite. `nil` = `AppDefaults.shared` (the app domain, write-gated), the production path.
    private let suiteName: String?
    private var defaults: UserDefaults {
        guard let suiteName, let d = UserDefaults(suiteName: suiteName) else { return AppDefaults.shared }
        return d
    }
    init(suiteName: String? = nil) { self.suiteName = suiteName }

    func loadDetailed() -> TopUpStateLoad {
        guard let stored = defaults.object(forKey: Self.key) else { return .none }
        guard let d = stored as? Data, let s = try? JSONDecoder().decode(TopUpState.self, from: d) else {
            return .unreadable
        }
        return .state(s)
    }
    func load() -> TopUpState? { loadDetailed().state }
    /// Defence in depth: never write over, or clear, a record that is present but will not decode.
    func save(_ s: TopUpState) {
        guard loadDetailed() != .unreadable else {
            NSLog("battery_app: Top Up save REFUSED — the stored record (%@) will not decode.", Self.key)
            return
        }
        if let d = try? JSONEncoder().encode(s) { defaults.set(d, forKey: Self.key) }
    }
    func clear() {
        guard loadDetailed() != .unreadable else {
            NSLog("battery_app: Top Up clear REFUSED — the stored record (%@) will not decode and is kept.", Self.key)
            return
        }
        defaults.removeObject(forKey: Self.key)
    }
    func setAsideUnreadable() {
        guard loadDetailed() == .unreadable, let stored = defaults.object(forKey: Self.key) else { return }
        let asideKey = "\(Self.key).unreadable.\(Int(Date().timeIntervalSince1970))"
        defaults.set(stored, forKey: asideKey)
        guard defaults.object(forKey: asideKey) != nil else { return }   // never remove what was not kept
        defaults.removeObject(forKey: Self.key)
        NSLog("battery_app: unreadable Top Up record set aside under %@.", asideKey)
    }
}

@MainActor
final class TopUpController: ObservableObject {
    /// .starting = the initial Set 100 is in flight (watcher inert); .climbing = watching for full /
    /// unplug / external change; .reverting = the pre-verified restore is in flight; .revertPending = the
    /// restore did not go through and waits to be tried again.
    enum Phase: Equatable { case idle, starting, climbing, reverting, revertPending }

    /// The flow truth the watcher reads — SoC + on-AC (the display proxy: full = SoC ≥ 100 on AC).
    /// `onAC` is nil when the power source was not read (QA round 1, T3): an unread source is neither
    /// "unplugged" nor "on AC", so the watcher decides neither on it.
    struct Reading { let soc: Int?; let onAC: Bool? }

    /// QA round 1, T2: a restore that gave up, for the notification observer. `sequence` makes two
    /// give-ups on the same limit two distinct values.
    struct RestoreGiveUp: Equatable { let limit: Int; let sequence: Int }

    @Published private(set) var phase: Phase = .idle {
        didSet { syncEngineFlag() }
    }
    @Published private(set) var note: String?
    @Published private(set) var capturedLimit: Int?
    @Published private(set) var soc: Int?            // for the "Topping up — 87% → 100" row
    /// QA round 1, T2: set when a restore gives up. The popover note is in memory only and is lost on
    /// relaunch, so NotificationCoordinator posts it as a setup-problem notification.
    @Published private(set) var lastRestoreGiveUp: RestoreGiveUp?

    private let engine: ChargeLimitEngine
    private let reading: () -> Reading
    private let store: any TopUpStoring
    private let now: () -> Date

    /// A forgotten Top Up older than 12 h must not pin 100 forever (sec 1).
    static let ttl: TimeInterval = 12 * 3600
    /// A failed restore is tried this many times in all, at least this far apart.
    static let maxRevertAttempts = 3
    static let revertRetryInterval: TimeInterval = 60
    private var startedAt: Date?
    private var revertAttempts = 0
    private var revertReason: String?
    /// True while `resumeOnLaunch` is still judging the saved record: the watcher stays out, because the
    /// limit may not have been read yet and an unread limit is not a change.
    private var launchReadPending = false
    /// True while an uninstall holds the controller: no watcher tick, and no restore Set.
    private(set) var automationSuspended = false
    /// In memory only: nil after a relaunch, so the first retry then does not wait.
    private var lastRevertAttemptAt: Date?

    /// QA round 1, T1 — copy ruled by the owner 2026-12-24. After a completed uninstall the app may still be
    /// running with the automation suspended; a Top Up then would set 100 that nothing reverts.
    /// Also the App Intent's text for that refusal.
    nonisolated static let suspendedRefusalNote = "Top Up is off — Battery is being uninstalled."
    /// QA round 1, F3 — copy ruled by the owner 2026-12-24.
    private static let suspendedCancelNote = "Top Up can't be cancelled while Battery is being uninstalled."

    private static func revertRetryNote(_ captured: Int) -> String {
        "Top Up: couldn't set your limit back to \(captured)% yet — trying again."
    }

    /// Final review F3: the unreadable-record note clears itself on the next successful USER Set (the
    /// user has now set a limit, which is what the note asks for). Armed only while that note is posted.
    private var unreadableNoteClearer: AnyCancellable?
    private var postedUnreadableNote: String?

    /// Redman sweep item 5: the stored Top Up record would not decode at launch. A Top Up WAS running
    /// (only `topUp()` writes the key) but what it captured is gone. The relaunch sets the bytes aside
    /// (F3), so this records what THIS launch found; a new Top Up clears it. NOT `@Published`: the
    /// disclosure rides the existing `note`; NSLog'd.
    private(set) var recordUnreadable = false

    /// The disclosure when an interrupted Top Up's record will not decode and the limit reads 100 (or
    /// cannot be read). Plain words; no autonomous Set is made, because nothing remembers the old limit.
    private static func unreadableRecordNote(limitKnownAt100: Bool) -> String {
        limitKnownAt100
            ? "A Top Up was interrupted and Battery couldn't read your limit from before it. Your limit is still 100% — set your usual limit again."
            : "A Top Up was interrupted and Battery couldn't read your limit from before it. Your limit may still be 100% — check it and set your usual limit again."
    }

    init(engine: ChargeLimitEngine,
         reading: @escaping () -> Reading,
         store: any TopUpStoring = UserDefaultsTopUpStore(),
         now: @escaping () -> Date = { Date() }) {
        self.engine = engine
        self.reading = reading
        self.store = store
        self.now = now
        // A saved record means the limit may still be a Top Up's 100 until `resumeOnLaunch` has looked,
        // so Pause is refused from construction: the app builds this before its popover and menu.
        if store.loadDetailed() != .none { engine.noteTopUp(inProgress: true) }
    }

    /// In-progress for the UI (the active pill replaces the Top Up button).
    var isInProgress: Bool { phase != .idle }

    /// Whether the UI should offer Cancel. Only while `.climbing` — `cancel()` no-ops in every other
    /// phase, and offering it during the in-flight Set of `.starting` / `.reverting` would promise an
    /// interruption we deliberately don't perform.
    ///
    /// This exists because the climb has NO guaranteed self-exit. `evaluate()` ends a climb on unplug, a
    /// limit change, SoC ≥ 100, or the 12 h TTL — and on macOS 27 a battery can sit on AC at a stale
    /// sub-limit hold (NotChargingReason 0x01000000) that IGNORES the raise to 100, so SoC never moves and
    /// none of the first three can ever fire. Owner hit exactly that: 80% on AC, limit 100, spinner pinned
    /// for the full TTL. Cancel is the escape hatch that makes any such stall recoverable.
    var canCancel: Bool { phase == .climbing }

    // MARK: - start (the button tap = user intent)

    /// What the START attempt resulted in, for the App Intent surface to report. The climb to 100 then
    /// revert runs over minutes via the snapshot loop, so an intent reports the START, not completion.
    enum StartOutcome: Equatable { case started, alreadyInProgress, refusedPaused, notReady, couldNotStart }

    @discardableResult
    func topUp() async -> StartOutcome {
        guard phase == .idle else { return .alreadyInProgress }
        // Idle with the engine flag on is the launch window: `resumeOnLaunch` will resume the saved Top Up.
        guard !engine.topUpInProgress else { return .alreadyInProgress }
        // QA round 1, T1: suspended by an uninstall — no restore would ever run, so never raise to 100.
        // After the guards above, so an owed restore's note is never overwritten.
        // Wave D (R-c): never over the give-up note — it asks the user to set the limit, and the refusal would
        // hide that (and `resumeAutomation` would then clear the refusal, leaving nothing).
        guard !automationSuspended else {
            if !showsGiveUpNote { note = Self.suspendedRefusalNote }
            return .couldNotStart
        }
        guard !engine.isPaused else { note = ChargeStatusStrings.topUpRefusedWhilePaused; return .refusedPaused }   // contradictory intents refused
        // A record still saved here was never resolved. While the limit reads 100 (the old Top Up's) or is
        // unknown, the record's baseline is the user's limit and is kept. Any other value was set since,
        // and is what they want now.
        let known: Int? = if case .known(let v) = engine.limit { v } else { nil }
        let reused: Int? = known == nil || known == 100 ? store.loadDetailed().state?.capturedLimit : nil
        guard let captured = reused ?? known else {
            note = "Top Up needs to read your limit first — try again in a moment."
            return .notReady
        }
        // Redman sweep item 5: a new Top Up is the one moment an unreadable old record may be replaced —
        // and even then its bytes are MOVED aside (kept under a dated key), never written over.
        if recordUnreadable || store.loadDetailed() == .unreadable {
            store.setAsideUnreadable()
            // Final review F7: re-read. If the old record is STILL unreadable the new one cannot be
            // written (the store refuses), and persist-before-Set is the invariant that lets a relaunch
            // revert a climb — so do not raise the limit at all. Abort, and say so.
            guard store.loadDetailed() != .unreadable else {
                NSLog("battery_app: Top Up refused — the previous Top Up record will not decode and could not "
                      + "be set aside, so a new one cannot be saved; the limit was not raised.")
                note = "Top Up couldn't start — its saved state couldn't be replaced."
                return .couldNotStart
            }
            recordUnreadable = false
        }
        phase = .starting
        note = nil
        capturedLimit = captured
        startedAt = now()
        revertAttempts = 0
        revertReason = nil
        lastRevertAttemptAt = nil
        soc = reading().soc
        store.save(TopUpState(capturedLimit: captured, startedAt: startedAt!))   // persist BEFORE the Set

        // The tap IS user intent → source `.user`, so the one-trigger schedule skip engages and
        // protects the climb from a mid-climb scheduled trigger (the asymmetry is the design).
        // Audit A1: gate on the keystone CommandOutcome, not a re-read of engine.limit. didWrite is true
        // on .applied OR .appliedUnconfirmed (a degraded write still climbs — the climb itself is the
        // behavioral confirmation); a real failure aborts honestly instead of inferring from a stale
        // value-compare that wrongly proceeds when the limit was ALREADY 100 and the Set failed.
        let outcome = await engine.userSetLimit(100)
        guard outcome.didWrite else {
            // The Set didn't take → abort. A reused record stays: the limit may still be 100.
            finish(note: "Top Up couldn't start", keepingRecord: reused != nil)
            return .couldNotStart
        }
        phase = .climbing
        return .started
    }

    // MARK: - uninstall suspension

    /// The saved record stays, so an aborted uninstall carries the Top Up on.
    func suspendAutomation() { automationSuspended = true }
    func resumeAutomation() {
        automationSuspended = false
        // The uninstall was aborted: what it made us say is no longer true.
        if note == Self.suspendedRefusalNote || note == Self.suspendedCancelNote { note = nil }
    }

    // MARK: - the watcher (driven by the app on every snapshot / limit change / diagnostics read)

    func evaluate() async {
        guard !launchReadPending, !automationSuspended else { return }
        if phase == .revertPending {
            await retryRevert()
            return
        }
        guard phase == .climbing else { return }

        // TTL: a forgotten Top Up cancels WITH a restore-attempt (pre-verified revert).
        if ttlExpired() {
            await revert(reason: "Top Up timed out — restoring your limit.")
            return
        }
        let r = reading()
        soc = r.soc

        // Unplug mid-climb → cancel + immediate restore (never leave 100 dangling). Only a READ
        // "on battery" is an unplug (T3).
        if r.onAC == false {
            await revert(reason: "Top Up ended — unplugged. Limit restored.")
            return
        }
        // Manual/external limit change mid-climb → cancel, NO restore (their value is the new intent).
        if engine.limit != .known(100) {
            finish(note: "Top Up ended — the limit was changed.")
            return
        }
        // Full (display proxy: SoC ≥ 100 on AC) → revert. Needs a READ "on AC" (T3).
        if r.onAC == true, (r.soc ?? 0) >= 100 {
            await revert(reason: nil)
        }
    }

    /// A restore is owed. A limit set by anyone since ends the wait at once, with no restore.
    private func retryRevert() async {
        soc = reading().soc
        if case .known(let v) = engine.limit, v != 100 {
            finish(note: "Top Up ended — the limit was changed.")
            return
        }
        // `abs`: a clock set back must not hold the retry until the wall clock catches up.
        if let last = lastRevertAttemptAt, abs(now().timeIntervalSince(last)) < Self.revertRetryInterval { return }
        await revert(reason: revertReason)
    }

    // MARK: - cancel button (intent custody still ours → the full revert path incl. pre-verification)

    func cancel() async {
        guard phase == .climbing else { return }
        if !automationSuspended { await revert(reason: "Top Up cancelled. Limit restored.") }
        // Refused by an uninstall, before or during the pre-revert read: say so.
        if automationSuspended, phase == .climbing { note = Self.suspendedCancelNote }
    }

    // MARK: - relaunch resilience

    func resumeOnLaunch() async {
        launchReadPending = true
        // Every exit: an exit that never touched `phase` must still release.
        defer {
            launchReadPending = false
            syncEngineFlag()
        }
        let saved: TopUpState
        switch store.loadDetailed() {
        case .none:
            return
        case .state(let s):
            saved = s
        case .unreadable:
            // Redman sweep item 5. Not "no Top Up": the record exists, so the limit was raised to 100,
            // and what it captured is gone. There is NO other witness of the pre-Top-Up limit (the
            // custody is the climb's own 100; the pause capture is unrelated), so ANY autonomous restore
            // would be a guess written to the hardware — the SWEEP H2 precedent (`restorePointLost`)
            // chose "proceed and warn, never guess" for exactly this shape. So: read the limit, make NO
            // Set, keep the record, and say it on the Top Up note when the pack is (or may be) at 100.
            // The 12 h TTL cannot apply — `startedAt` is in the unreadable bytes.
            recordUnreadable = true
            await engine.sync(.verify)   // B5: a precondition read — never rate-gated
            let current = engine.limit.knownValue ?? engine.lastSetCustody?.value
            NSLog("battery_app: the saved Top Up record will not decode — a Top Up was interrupted; limit "
                  + "now reads %@. No restore attempted (the previous limit is unknown); record set aside.",
                  current.map { "\($0)%" } ?? "unknown")
            if current == nil || current == 100 {
                postUnreadableRecordNote(Self.unreadableRecordNote(limitKnownAt100: current == 100))
            }
            // Final review F3: the record has nothing left to do — a KNOWN limit other than 100 means the
            // climb is over; otherwise the one thing it could still do (prompt the user) has just been
            // done. So it is moved aside (KEPT, byte-identical, dated key — never cleared) and the next
            // launch finds no record: the note is shown ONCE per unreadable record, not at every launch
            // for a user who keeps 100%.
            store.setAsideUnreadable()
            return
        }
        capturedLimit = saved.capturedLimit
        startedAt = saved.startedAt
        revertAttempts = saved.revertAttempts
        revertReason = saved.revertReason
        soc = reading().soc
        phase = .climbing

        // TTL on launch → cancel-with-restore-attempt.
        if ttlExpired() {
            await revert(reason: "Top Up timed out — restoring your limit.")
            return
        }
        // 4.I addendum: consult the limit where we consulted the Get. Verified mode → engine.limit
        // reflects the read. Degraded mode → the Get can't verify, so fall back to the persisted
        // LastSetTracker custody (our last write). custody == 100 → the climb is intact, resume;
        // else cancel per the existing rule.
        await engine.sync(.verify)   // B5: a precondition read — never rate-gated
        // Redman sweep item 6: NO witness is not evidence of a change. With the Get unavailable and no
        // readable custody (never written, or written but unreadable — `engine.custodyUnreadable`),
        // nothing says whether the climb is intact. The old `current != 100` read that `nil` as "the
        // limit was changed": it deleted a VALID Top Up record and attempted no restore, leaving the
        // pack at 100 under a note blaming the user. The safe answer is the pre-verified RESTORE to the
        // captured limit — the user's own value; staying at 100 is the battery-ageing direction this app
        // exists to prevent, and `revert` already re-reads first and refuses to restore over a read
        // that shows a real change.
        //
        // KNOWN EXPOSURE (final review F4), stated so it is not mistaken for a guarantee: `revert`'s
        // re-read can only refuse over a change it can SEE. In degraded mode (no Get) with an unreadable
        // custody it sees nothing, so if the user changed the limit OUTSIDE the app while it was not
        // running (System Settings, another tool), this restore writes the captured limit over that
        // change. It is the same exposure the 12 h TTL path already carries — `revert` from the TTL
        // branch above takes the identical `.unknown → proceed` route — and it is accepted for the same
        // reason: with no witness either way, the user's own pre-Top-Up limit is the safer write than
        // leaving 100. Verified mode (a working Get) and a readable custody both close it.
        guard let current = engine.limit.knownValue ?? engine.lastSetCustody?.value else {
            NSLog("battery_app: Top Up relaunch — no readable limit and no readable custody%@; restoring the "
                  + "captured limit rather than abandoning the record.",
                  engine.custodyUnreadable ? " (the saved custody will not decode)" : "")
            await revert(reason: "Top Up couldn't be confirmed after relaunch — restoring your limit.")
            return
        }
        // A Cancel during the read above owns the record and the note from here.
        guard phase == .climbing else { return }
        if current != 100 {
            finish(note: "Top Up ended — the limit was changed.")
        } else if saved.revertAttempts > 0 {
            // A restore was already owed.
            phase = .revertPending
            note = Self.revertRetryNote(saved.capturedLimit)
        }
        // else: stay .climbing; evaluate() resumes on the next tick.
    }

    /// The 12 h TTL on the wall clock (QA round 1, T4). A clock set back makes the age negative; that
    /// reads as "just started": the start moves to now, and is saved, so the TTL counts from here and
    /// not from a moment the clock has not reached yet. A forward step is NOT shortened (no ruling).
    private func ttlExpired() -> Bool {
        guard let s = startedAt else { return false }
        let n = now()
        let age = n.timeIntervalSince(s)
        if age < 0 {
            startedAt = n
            if let captured = capturedLimit {
                store.save(TopUpState(capturedLimit: captured, startedAt: n,
                                      revertAttempts: revertAttempts, revertReason: revertReason))
            }
            return false
        }
        return age > Self.ttl
    }

    /// For a launch that will not call `resumeOnLaunch` (setup not operational): nothing restores this
    /// session, so Pause is not held. The record stays for the next launch.
    func abandonLaunchResume() { syncEngineFlag() }

    private func syncEngineFlag() { engine.noteTopUp(inProgress: phase != .idle, canCancel: canCancel) }

    // MARK: - revert (pre-verified — the pre-Resume pattern)

    private func revert(reason: String?) async {
        guard phase == .climbing || phase == .revertPending else { return }
        let entryPhase = phase
        phase = .reverting
        let captured = capturedLimit

        // Pre-revert verification: Get the current limit. 4.I addendum: a degraded Get now KEEPS the
        // persisted custody (engine.limit stays .known) rather than blanking. The staleness switch below
        // is unchanged. Audit A1: the verified-vs-unconfirmed caveat is no longer inferred from this
        // pre-revert read — it now comes from the RESTORE Set's own CommandOutcome (.applied vs
        // .appliedUnconfirmed), which is strictly more accurate (it reflects whether the restore itself
        // was read-verified, not whether the pre-revert read was).
        await engine.sync(.verify)   // B5: the pre-revert precondition read — never rate-gated
        // Suspended (perhaps during that read): a Set now could undo the uninstall's restore to 100.
        // Back to where it was, with the record kept.
        guard !automationSuspended else {
            phase = entryPhase
            return
        }
        switch engine.limit {
        case .known(100):
            break                                      // intact (verified read OR custody == 100)
        case .known:
            // A different value — an OBSERVED external change (verified) or a divergent custody →
            // the climb is stale → CANCEL, no restore.
            finish(note: "Top Up ended — the limit was changed.")
            return
        case .unknown:
            break                                      // No custody (degraded, fresh) — proceed on
                                                       // behavioral custody; the restore outcome carries the caveat.
        }
        if let captured {
            // source `.topUp` → sets NO schedule skip (runner keys on `== .user`) + "Top Up:" prefix.
            let outcome = await engine.userSetLimit(captured, source: .topUp)
            let base = reason ?? "Top Up: limit restored to \(captured)%"
            switch outcome {
            case .applied:
                finish(note: base)                     // read-verified restore
            case .appliedUnconfirmed:
                finish(note: base + " — read-back unavailable, confirmed by behavior")
            // A1: from here the restore did NOT go through — never claim it was restored.
            case .issueFailed, .busy, .mismatch(observed: 100):
                revertFailed(captured, reason: reason)
            case .mismatch, .invalidTarget:
                giveUp(captured)                       // another value took, or ours cannot be set
            }
        } else {
            finish(note: reason)
        }
    }

    /// The limit is still the Top Up's 100: keep the record and wait, up to `maxRevertAttempts`.
    private func revertFailed(_ captured: Int, reason: String?) {
        revertAttempts += 1
        guard revertAttempts < Self.maxRevertAttempts, let startedAt else {
            giveUp(captured)
            return
        }
        revertReason = reason
        store.save(TopUpState(capturedLimit: captured, startedAt: startedAt,
                              revertAttempts: revertAttempts, revertReason: reason))
        lastRevertAttemptAt = now()
        phase = .revertPending
        note = Self.revertRetryNote(captured)
    }

    /// True while the note on show is the last give-up's (QA round 1, wave D, R-c).
    private var showsGiveUpNote: Bool { note != nil && note == postedGiveUpNote }
    private var postedGiveUpNote: String?

    private func giveUp(_ captured: Int) {
        let text = "Top Up: couldn't set your limit back to \(captured)% — set it manually."
        finish(note: text)
        postedGiveUpNote = text
        lastRestoreGiveUp = RestoreGiveUp(limit: captured, sequence: (lastRestoreGiveUp?.sequence ?? 0) + 1)
    }

    /// F3: post the unreadable-record note and arm its one-shot clear on the next successful user Set.
    private func postUnreadableRecordNote(_ text: String) {
        note = text
        postedUnreadableNote = text
        unreadableNoteClearer = engine.$lastSetCustody
            .dropFirst()
            .sink { [weak self] custody in
                MainActor.assumeIsolated {
                    // A custody write IS a Set that landed; only a USER-sourced one answers the note.
                    guard let self, custody != nil, self.engine.lastCommandSource == .user else { return }
                    if self.note == self.postedUnreadableNote { self.note = nil }
                    self.postedUnreadableNote = nil
                    self.unreadableNoteClearer = nil
                }
            }
    }

    private func finish(note: String?, keepingRecord: Bool = false) {
        phase = .idle
        capturedLimit = nil
        startedAt = nil
        revertAttempts = 0
        revertReason = nil
        lastRevertAttemptAt = nil
        if !keepingRecord { store.clear() }
        self.note = note
    }
}
