import XCTest

/// Sprint 3.7 STAGE 2 — registration / approval / sec-6b migration DECISION logic, driven through the
/// `DaemonService` seam (host-app-free; no live SMAppService). Covers old-present (upgrade) and
/// old-absent (clean install), plus the macOS-26 fullPath-nil unregister/re-register mitigation.
final class HelperRegistrationTests: XCTestCase {

    private enum MockError: Error { case boom }

    /// In-memory `DaemonService`. The seam deliberately models STATUS PROGRESSION + throw behavior
    /// (not SMAppService's internals): a settable status, register/unregister counters, optional
    /// register/unregister errors, and an `onRegister` closure to model the status advancing.
    private final class MockDaemonService: DaemonService {
        var statusValue: DaemonServiceStatus
        private(set) var registerCount = 0
        private(set) var unregisterCount = 0
        var registerError: Error?
        var unregisterError: Error?
        var onRegister: ((MockDaemonService) -> Void)?
        init(_ status: DaemonServiceStatus) { statusValue = status }
        func register() throws { registerCount += 1; if let e = registerError { throw e }; onRegister?(self) }
        func unregister() throws { unregisterCount += 1; if let e = unregisterError { throw e } }
    }

    // MARK: status → honest UI state
    func testUIStateMapping() {
        XCTAssertEqual(HelperRegistrar.uiState(for: .enabled), .enabled)
        XCTAssertEqual(HelperRegistrar.uiState(for: .requiresApproval), .requiresApproval)
        XCTAssertEqual(HelperRegistrar.uiState(for: .notRegistered), .notRegistered)
        XCTAssertEqual(HelperRegistrar.uiState(for: .notFound), .notFound)
        XCTAssertTrue(HelperUIState.requiresApproval.shouldOpenLoginItems)
        XCTAssertFalse(HelperUIState.enabled.shouldOpenLoginItems)
    }

    // MARK: sec-6b migration decision
    func testMigrationAction_oldPresent_migrates() {
        XCTAssertEqual(HelperRegistrar.migrationAction(oldStatus: .enabled), .migrateFromOld)
        XCTAssertEqual(HelperRegistrar.migrationAction(oldStatus: .requiresApproval), .migrateFromOld)
    }
    func testMigrationAction_oldAbsent_none() {
        XCTAssertEqual(HelperRegistrar.migrationAction(oldStatus: .notRegistered), .none)
        XCTAssertEqual(HelperRegistrar.migrationAction(oldStatus: .notFound), .none)
    }

    // MARK: ensureRegistered
    func testEnsureRegistered_alreadyEnabled_noRegisterCall() {
        let s = MockDaemonService(.enabled)
        XCTAssertEqual(HelperRegistrar.ensureRegistered(s), .enabled)
        XCTAssertEqual(s.registerCount, 0)
    }
    func testEnsureRegistered_registerDrivesToRequiresApproval() {
        let s = MockDaemonService(.notRegistered)
        s.onRegister = { $0.statusValue = .requiresApproval }
        XCTAssertEqual(HelperRegistrar.ensureRegistered(s), .requiresApproval)
        XCTAssertEqual(s.registerCount, 1)
    }
    func testEnsureRegistered_fullPathNil_reregisterRecovers() {
        let s = MockDaemonService(.notRegistered)
        // Model the macOS-26 NON-IDEMPOTENCY: a re-register succeeds ONLY after an intervening
        // unregister. This makes the test PROVE the unregister is load-bearing + correctly ordered —
        // dropping `try? service.unregister()` would leave the mock stuck → .needsManualReset → fail.
        s.onRegister = { svc in if svc.unregisterCount >= 1 && svc.registerCount >= 2 { svc.statusValue = .enabled } }
        XCTAssertEqual(HelperRegistrar.ensureRegistered(s), .enabled)
        XCTAssertEqual(s.unregisterCount, 1, "the fullPath-nil mitigation unregistered once")
        XCTAssertEqual(s.registerCount, 2, "initial register + one re-register")
    }

    func testEnsureRegistered_registerThrows_failsClosedNoTrap() {
        let s = MockDaemonService(.notRegistered)
        s.registerError = MockError.boom   // every register() throws (the throw-shaped fullPath-nil case)
        XCTAssertEqual(HelperRegistrar.ensureRegistered(s), .needsManualReset,
                       "a throwing register must be caught and surfaced as an honest stuck state, never trap")
        XCTAssertEqual(s.registerCount, 2)
        XCTAssertEqual(s.unregisterCount, 1)
    }
    func testEnsureRegistered_fullPathNil_stillStuck_needsManualReset() {
        let s = MockDaemonService(.notRegistered)   // register never advances the status
        XCTAssertEqual(HelperRegistrar.ensureRegistered(s), .needsManualReset)
        XCTAssertEqual(s.registerCount, 2)
        XCTAssertEqual(s.unregisterCount, 1)
    }

    // MARK: migrateAndRegister (the full sec-6b orchestration)
    func testMigrateAndRegister_upgrade_firesNoticeAndUnregistersOld() {
        let old = MockDaemonService(.enabled)
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .requiresApproval }
        var noticeFired = false
        let state = HelperRegistrar.migrateAndRegister(old: old, new: new, registrationGate: { .permitted }, onMigrationNotice: { noticeFired = true })
        XCTAssertTrue(noticeFired, "an upgrade with an old registration must fire the one-time notice")
        XCTAssertEqual(old.unregisterCount, 1, "the old SMC helper must be unregistered")
        XCTAssertEqual(state, .requiresApproval)
    }
    func testMigrateAndRegister_cleanInstall_noNotice() {
        let old = MockDaemonService(.notFound)
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .enabled }
        var noticeFired = false
        let state = HelperRegistrar.migrateAndRegister(old: old, new: new, registrationGate: { .permitted }, onMigrationNotice: { noticeFired = true })
        XCTAssertFalse(noticeFired, "a clean install must NOT fire the migration notice")
        XCTAssertEqual(old.unregisterCount, 0)
        XCTAssertEqual(state, .enabled)
    }

    func testMigrateAndRegister_oldUnregisterThrows_stillRegistersNew() {
        let old = MockDaemonService(.enabled)
        old.unregisterError = MockError.boom         // the old-helper unregister fails…
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .requiresApproval }
        let state = HelperRegistrar.migrateAndRegister(old: old, new: new, registrationGate: { .permitted }, onMigrationNotice: {})
        XCTAssertEqual(new.registerCount, 1, "a throwing old-unregister must NOT abort fresh registration")
        XCTAssertEqual(state, .requiresApproval, "fresh registration still proceeds (the fresh identity stands alone)")
    }

    func testMigrateAndRegister_preflightFails_refusesToRegister() {
        // sec 6 preflight: a bundled helper that does NOT satisfy the codified DR must be refused.
        let old = MockDaemonService(.notFound)
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .enabled }
        var noticeFired = false
        let state = HelperRegistrar.migrateAndRegister(
            old: old, new: new,
            registrationGate: { .permitted },
            validateNewBinary: { false },            // DR preflight FAILS (mis-signed helper)
            onMigrationNotice: { noticeFired = true })
        XCTAssertEqual(state, .signatureMismatch, "a DR-preflight failure must surface signatureMismatch")
        XCTAssertEqual(new.registerCount, 0, "must NOT register a helper that fails its codified DR")
        XCTAssertFalse(noticeFired, "must not run migration when refusing to register")
    }

    // MARK: R7 — register only from a root-owned, read-only bundle
    private func entry(_ uid: UInt32?, _ w: Bool?) -> BundlePathCustody {
        .init(path: "/A/Battery.app", ownerUID: uid, writableByUser: w)
    }

    func testGatePermitsRootOwnedReadOnly() {
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(0, false)], isDebugBuild: false), .permitted)
    }
    func testGateRefusesAUserCopy() {
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(0, false), entry(501, true)], isDebugBuild: false),
                       .refused("/A/Battery.app isn't owned by root"))
    }
    func testGateRefusesRootOwnedButWritable() {
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(0, true)], isDebugBuild: false),
                       .refused("/A/Battery.app can be changed without an admin password"))
    }
    func testGateRefusesUnreadCustody() {
        let unread = RegistrationGate.refused("couldn't read who owns /A/Battery.app")
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(nil, false)], isDebugBuild: false), unread)
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(0, nil)], isDebugBuild: false), unread)
        // Unread outranks a later, more specific refusal: the order is fixed.
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(501, true), entry(nil, false)], isDebugBuild: false), unread)
    }
    func testGateRefusesNoEntries() {
        guard case .refused = HelperRegistrar.registrationGate([], isDebugBuild: false) else { return XCTFail() }
    }
    func testDebugOverridePermitsAndSaysWhy() {
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(501, true)], isDebugBuild: true),
                       .permittedDebugOverride("/A/Battery.app isn't owned by root"))
    }
    func testDebugBuildOfAnInstalledCopyIsPlainlyPermitted() {
        XCTAssertEqual(HelperRegistrar.registrationGate([entry(0, false)], isDebugBuild: true), .permitted)
    }

    func testRefusedGateRegistersAndUnregistersNothing() {
        let old = MockDaemonService(.enabled)
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .enabled }
        var noticeFired = false
        var logged: [String] = []
        let state = HelperRegistrar.migrateAndRegister(
            old: old, new: new, registrationGate: { .refused("x") },
            onMigrationNotice: { noticeFired = true }, logger: { logged.append($0) })
        XCTAssertEqual(state, .untrustedLocation)
        XCTAssertEqual(new.registerCount, 0)
        XCTAssertEqual(new.unregisterCount, 0)
        XCTAssertEqual(old.unregisterCount, 0)
        XCTAssertFalse(noticeFired)
        XCTAssertTrue(logged.contains { $0.contains("x") }, "the refusal reason is logged")
    }

    func testDebugOverrideRegistersAndLogsTheReason() {
        let old = MockDaemonService(.notFound)
        let new = MockDaemonService(.notRegistered)
        new.onRegister = { $0.statusValue = .enabled }
        var logged: [String] = []
        let state = HelperRegistrar.migrateAndRegister(
            old: old, new: new, registrationGate: { .permittedDebugOverride("why") },
            onMigrationNotice: {}, logger: { logged.append($0) })
        XCTAssertEqual(state, .enabled)
        XCTAssertEqual(new.registerCount, 1)
        XCTAssertTrue(logged.contains("DEBUG build: registering the helper from a copy that is not root-owned — why"))
    }

    // MARK: the reader, on a temp bundle this user owns

    private func tempBundle(withPlist: Bool) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("custody-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Battery.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        let daemons = app.appendingPathComponent("Contents/Library/LaunchDaemons")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: daemons, withIntermediateDirectories: true)
        try Data().write(to: macOS.appendingPathComponent("helper"))
        if withPlist { try Data().write(to: daemons.appendingPathComponent("EnergyHelper.plist")) }
        return app
    }

    func testReaderOnATempUserBundleReadsUserOwnedAndWritable() throws {
        let app = try tempBundle(withPlist: true)
        let entries = BundleCustodyReader.read(bundleURL: app, helperName: "helper", plistName: "EnergyHelper.plist")
        XCTAssertEqual(entries.map(\.path), [
            app.path, app.path + "/Contents", app.path + "/Contents/MacOS",
            app.path + "/Contents/MacOS/helper", app.path + "/Contents/Library/LaunchDaemons/EnergyHelper.plist",
        ])
        for e in entries {
            XCTAssertEqual(e.ownerUID, getuid(), e.path)
            XCTAssertEqual(e.writableByUser, true, e.path)
        }
        guard case .refused = HelperRegistrar.registrationGate(entries, isDebugBuild: false) else { return XCTFail() }
    }

    func testReaderLeavesAMissingPathUnread() throws {
        let app = try tempBundle(withPlist: false)
        let entries = BundleCustodyReader.read(bundleURL: app, helperName: "helper", plistName: "EnergyHelper.plist")
        XCTAssertEqual(entries.count, 5)
        XCTAssertNil(entries.last?.ownerUID)
        XCTAssertNil(entries.last?.writableByUser)
    }

    func testUntrustedLocationGuidanceNamesTheInstaller() {
        // Wave D (ruled by the owner 2026-12-24): plain words on screen, the installer in the log.
        XCTAssertEqual(HelperUIState.untrustedLocation.guidance,
                       "Not the installed copy, so the energy helper is off. Open Battery from Applications.")
        XCTAssertFalse(HelperUIState.untrustedLocation.guidance.contains("install-release.sh"))
        XCTAssertTrue(HelperUIState.untrustedLocation.logDetail?.contains("install-release.sh") ?? false)
    }

    func testThePlainGuidanceKeepsTheTechnicalDetailForTheLog() {
        XCTAssertEqual(HelperUIState.needsManualReset.guidance,
                       "The energy helper is stuck. Restart your Mac, then open Battery again.")
        XCTAssertTrue(HelperUIState.needsManualReset.logDetail?.contains("sudo sfltool resetbtm") ?? false,
                      "the reset command stays in the log")
        XCTAssertEqual(HelperUIState.signatureMismatch.guidance,
                       "This copy of Battery wasn't built to run its energy helper. Reinstall Battery.")
        XCTAssertTrue(HelperUIState.signatureMismatch.logDetail?.contains("signature") ?? false)
        for state in [HelperUIState.needsManualReset, .signatureMismatch, .untrustedLocation] {
            XCTAssertFalse(state.guidance.contains("sfltool") || state.guidance.contains("`"), "\(state): no command on screen")
        }
        XCTAssertNil(HelperUIState.enabled.logDetail)
    }
    // MARK: - QA round 1, D2: Login Items opens on its own at most once per version

    func testLoginItemsAutoOpenDecision() {
        XCTAssertTrue(LoginItemsAutoOpen.shouldOpen(state: .requiresApproval, currentVersion: "1.2", lastOpenedVersion: nil))
        XCTAssertFalse(LoginItemsAutoOpen.shouldOpen(state: .requiresApproval, currentVersion: "1.2", lastOpenedVersion: "1.2"))
        XCTAssertTrue(LoginItemsAutoOpen.shouldOpen(state: .requiresApproval, currentVersion: "1.3", lastOpenedVersion: "1.2"),
                      "a new version asks once more")
        XCTAssertFalse(LoginItemsAutoOpen.shouldOpen(state: .enabled, currentVersion: "1.2", lastOpenedVersion: nil))
        XCTAssertFalse(LoginItemsAutoOpen.shouldOpen(state: .requiresApproval, currentVersion: nil, lastOpenedVersion: nil),
                       "an unread version cannot be recorded, so it never opens")
    }

    func testLoginItemsAutoOpenClaimsOncePerVersion() {
        let suite = "test.loginitems.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults))
        for _ in 0..<3 {
            XCTAssertFalse(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults),
                           "every later launch of 1.2 relies on the banner")
        }
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.3", defaults: defaults))

        defaults.set(42, forKey: LoginItemsAutoOpen.defaultsKey)   // not a string: no record
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.3", defaults: defaults))
        XCTAssertEqual(defaults.string(forKey: LoginItemsAutoOpen.defaultsKey), "1.3")
    }

    func testAnEnabledReadReArmsTheLoginItemsAutoOpen() {
        let suite = "test.loginitems.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults))
        XCTAssertFalse(LoginItemsAutoOpen.claim(state: .enabled, currentVersion: "1.2", defaults: defaults))
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults),
                      "a reset after an approval opens Login Items once again")

        // A read that happens after launch (the health model's refresh) re-arms too; other states do not.
        for state in [HelperUIState.notRegistered, .notFound, .needsManualReset, .signatureMismatch, .untrustedLocation] {
            LoginItemsAutoOpen.rearmIfEnabled(state: state, defaults: defaults)
        }
        XCTAssertFalse(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults))
        LoginItemsAutoOpen.rearmIfEnabled(state: .enabled, defaults: defaults)
        XCTAssertTrue(LoginItemsAutoOpen.claim(state: .requiresApproval, currentVersion: "1.2", defaults: defaults))
    }

    // Wave D fix round 1 (review M-5), then #35 follow-up (the owner's pick B): the hover points at Settings, where the
    // reset command is selectable and copyable, instead of carrying a command nobody can copy from a tooltip.
    func testTheStuckHelperHoverPointsAtTheResetCommandInSettings() {
        let hover = HelperUIState.needsManualReset.hoverDetail ?? ""
        XCTAssertTrue(hover.hasPrefix(HelperUIState.needsManualReset.guidance))
        XCTAssertTrue(hover.contains("Settings › General"))
        XCTAssertEqual(HelperUIState.needsManualReset.resetCommand, "sudo sfltool resetbtm")
        for state in [HelperUIState.enabled, .requiresApproval, .notRegistered, .notFound, .signatureMismatch, .untrustedLocation] {
            XCTAssertNil(state.resetCommand, "\(state)")
        }
        XCTAssertFalse(hover.contains("help page"))
        for state in [HelperUIState.enabled, .requiresApproval, .notRegistered, .notFound, .signatureMismatch, .untrustedLocation] {
            XCTAssertNil(state.hoverDetail, "\(state)")
        }
    }
}
