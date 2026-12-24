import Foundation
import Shared   // EnergyModeValue / EnergySource / EnergyModeCommand

// MARK: - 5.5 Cut 2: LIVE uninstall seams
//
// The coordinator and its ordering proofs are in app/App/UninstallCoordinator.swift. These live
// conformances drive the real @MainActor engines. They moved here from BatteryApp.swift (QA round 1,
// U1) because app/ChargeControl compiles whole into the test target, so the waits and the limit
// re-read are testable host-app-free. Every type they touch (ChargeLimitEngine, ScheduleRunner,
// TopUpController, AutoEnergyModeRunner, EnergyModeController, SetupFlow, DaemonService) already
// compiles there. Only `LiveScheduleClearing` and `LiveAppResidueRemoving` stay in BatteryApp.swift:
// they need no wait and are thin bridges over the helper client and the app's own bundle domain.

/// How the waits below sleep. Injected so a test can step the wait without burning wall-clock.
typealias UninstallSleep = @MainActor (_ nanoseconds: UInt64) async -> Void

enum UninstallWait {
    static let live: UninstallSleep = { try? await Task.sleep(nanoseconds: $0) }

    /// Sleep in `interval` steps while `isBusy` holds, at most `maxSpins` times. True when it cleared,
    /// false when the cap was reached with it still busy (the caller then goes on and is refused or
    /// dropped honestly by the engine, which is the same outcome as before the wait existed).
    @MainActor
    @discardableResult
    static func whileBusy(_ isBusy: () -> Bool, intervalNanoseconds: UInt64, maxSpins: Int,
                          sleep: UninstallSleep) async -> Bool {
        var spins = 0
        while isBusy() {
            guard spins < maxSpins else { return false }
            await sleep(intervalNanoseconds)
            spins += 1
        }
        return true
    }
}

/// The automation the uninstall stops: the schedule, Top Up and auto Energy Mode.
@MainActor protocol AutomationSuspendable: AnyObject {
    func suspendAutomation()
    func resumeAutomation()
}
extension ScheduleRunner: AutomationSuspendable {}
extension TopUpController: AutomationSuspendable {}
extension AutoEnergyModeRunner: AutomationSuspendable {}

/// Suspend the three things that change the limit or the Energy Mode on their own.
@MainActor
final class LiveAutomationQuiescing: AutomationQuiescing {
    /// 50 ms × 20 = 1 s for an auto Energy Mode set already with the helper.
    static let autoEnergyWait = (interval: UInt64(50_000_000), maxSpins: 20)
    /// 100 ms × 180 = 18 s for a Top Up restore or scheduled Set already past its gate.
    static let commandWait = (interval: UInt64(100_000_000), maxSpins: 180)

    private let automation: [any AutomationSuspendable]
    private let autoEnergySetInFlight: @MainActor () -> Bool
    private let commandInFlight: @MainActor () -> Bool
    private let sleep: UninstallSleep

    init(automation: [any AutomationSuspendable],
         autoEnergySetInFlight: @escaping @MainActor () -> Bool,
         commandInFlight: @escaping @MainActor () -> Bool,
         sleep: @escaping UninstallSleep = UninstallWait.live) {
        self.automation = automation
        self.autoEnergySetInFlight = autoEnergySetInFlight
        self.commandInFlight = commandInFlight
        self.sleep = sleep
    }

    convenience init(scheduleRunner: ScheduleRunner, topUp: TopUpController, autoEnergy: AutoEnergyModeRunner,
                     engine: ChargeLimitEngine) {
        self.init(automation: [scheduleRunner, topUp, autoEnergy],
                  autoEnergySetInFlight: { [weak autoEnergy] in autoEnergy?.isSetInFlight ?? false },
                  commandInFlight: { [weak engine] in engine?.commandInFlight ?? false })
    }

    func quiesce() async {
        for a in automation { a.suspendAutomation() }
        // An auto set already with the helper: the controller would drop step 2's restore while it is
        // pending.
        await UninstallWait.whileBusy(autoEnergySetInFlight, intervalNanoseconds: Self.autoEnergyWait.interval,
                                      maxSpins: Self.autoEnergyWait.maxSpins, sleep: sleep)
        // A Top Up restore or scheduled Set already past its gate holds `commandInFlight` for up to
        // ~17 s; step 1 would be refused as busy.
        await UninstallWait.whileBusy(commandInFlight, intervalNanoseconds: Self.commandWait.interval,
                                      maxSpins: Self.commandWait.maxSpins, sleep: sleep)
    }

    func resume() {
        for a in automation { a.resumeAutomation() }
    }
}

/// Restore the charge limit to 100% via the LIVE engine (source `.user` — the scheduler must not fight it).
@MainActor
final class LiveLimitRestoring: LimitRestoring {
    /// 50 ms × 20 = 1 s cap; then the single retry runs regardless.
    static let idleWait = (interval: UInt64(50_000_000), maxSpins: 20)

    private let engine: ChargeLimitEngine
    private let setupState: @MainActor () -> SetupFlow.SetupState
    private let sleep: UninstallSleep

    init(engine: ChargeLimitEngine, setupState: @escaping @MainActor () -> SetupFlow.SetupState,
         sleep: @escaping UninstallSleep = UninstallWait.live) {
        self.engine = engine
        self.setupState = setupState
        self.sleep = sleep
    }

    func restoreFullLimit() async -> CommandOutcome { await engine.userSetLimit(100, source: .user) }

    func currentLimit() async -> Int? {
        await engine.sync(.verify)   // a precondition read, never rate-gated
        // A failed read leaves `limit` at our own last write (100 after step 1), which is not a read.
        return engine.syncProblem == nil ? engine.limit.knownValue : nil
    }

    func waitUntilIdle() async {
        // Bounded wait for a concurrent command's `commandInFlight` to clear (the uninstall run is the
        // sole driver, so this rarely spins).
        await UninstallWait.whileBusy({ [engine] in engine.commandInFlight },
                                      intervalNanoseconds: Self.idleWait.interval,
                                      maxSpins: Self.idleWait.maxSpins, sleep: sleep)
    }

    func custodyStillAbsent() -> Bool {
        engine.lastSetCustody == nil && !engine.custodyUnreadable
    }

    func restoreIsUnneeded() -> Bool {
        Self.restoreIsUnneeded(custody: engine.lastSetCustody, custodyUnreadable: engine.custodyUnreadable,
                               setup: setupState())
    }

    /// QA round 1, U3. Both halves must be KNOWN. An unreadable custody record is not "never set", and
    /// `.unknown` / `.listUnavailable` setup states are not "not set up" — each answers false.
    static func restoreIsUnneeded(custody: LastSetCustody?, custodyUnreadable: Bool,
                                  setup: SetupFlow.SetupState) -> Bool {
        guard custody == nil, !custodyUnreadable else { return false }
        if case .missing = setup { return true }
        return false
    }
}

/// Restore Energy Mode to Automatic on ALL sources via the LIVE controller. Validate first, wait out a
/// set already in flight (QA round 1, U4: the controller DROPS a set while it is busy, which used to
/// fail step 2), then bridge the completion to an awaitable Bool (the Energy-intent precedent).
@MainActor
final class LiveEnergyRestoring: EnergyRestoring {
    /// 100 ms × 260 = 26 s: just above the controller's own 25 s backstop, so an in-flight set always
    /// settles inside the wait.
    static let busyWait = (interval: UInt64(100_000_000), maxSpins: 260)

    private let controller: EnergyModeController
    private let sleep: UninstallSleep

    init(controller: EnergyModeController, sleep: @escaping UninstallSleep = UninstallWait.live) {
        self.controller = controller
        self.sleep = sleep
    }

    func restoreAutomatic() async -> Bool {
        let mode = EnergyModeValue.automatic.rawValue
        let source = EnergySource.all.rawValue
        guard EnergyModeCommand.validate(mode: mode, source: source) != nil else { return false }
        await UninstallWait.whileBusy({ [controller] in controller.isBusy },
                                      intervalNanoseconds: Self.busyWait.interval,
                                      maxSpins: Self.busyWait.maxSpins, sleep: sleep)
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            controller.setMode(mode, source: source) { result in
                if case .success = result { cont.resume(returning: true) } else { cont.resume(returning: false) }
            }
        }
    }
}
