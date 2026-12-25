import Foundation

// Sprint 3.7 STAGE 2 — registration / approval / migration DECISION logic, host-app-free + seamed so
// it is unit-testable without ServiceManagement or an installed daemon. The thin SMAppService adapter
// (LiveDaemonService) lives in an app-only file; tests drive a mock `DaemonService`.

/// The SMAppService daemon states we act on (seam mirror of `SMAppService.Status`).
public enum DaemonServiceStatus: Equatable, Sendable {
    case enabled            // registered + approved → ready
    case requiresApproval   // registered, awaiting the user's approval in Login Items & Extensions
    case notRegistered      // not registered yet
    case notFound           // bundle/plist not found (a packaging problem)
}

/// Seam over a registerable daemon (SMAppService in production; a mock in tests).
public protocol DaemonService: AnyObject {
    var statusValue: DaemonServiceStatus { get }
    func register() throws
    func unregister() throws
}

/// Who owns one path of the running bundle, and whether this user can write it. nil means the read
/// failed: an unread path is neither root-owned nor read-only.
public struct BundlePathCustody: Equatable, Sendable {
    public let path: String
    public let ownerUID: UInt32?
    public let writableByUser: Bool?

    public init(path: String, ownerUID: UInt32?, writableByUser: Bool?) {
        self.path = path
        self.ownerUID = ownerUID
        self.writableByUser = writableByUser
    }
}

/// Whether this copy of the app may register the root helper. launchd runs the helper from inside the
/// bundle, so whatever can edit the bundle edits what runs as root.
public enum RegistrationGate: Equatable, Sendable {
    case permitted
    /// A Debug build that would have been refused; carries the reason so it gets logged.
    case permittedDebugOverride(String)
    case refused(String)
}

/// The live reads behind `HelperRegistrar.registrationGate`: the paths that decide what launchd execs.
enum BundleCustodyReader {
    static func read(bundleURL: URL, helperName: String, plistName: String) -> [BundlePathCustody] {
        [bundleURL,
         bundleURL.appendingPathComponent("Contents"),
         bundleURL.appendingPathComponent("Contents/MacOS"),
         bundleURL.appendingPathComponent("Contents/MacOS/\(helperName)"),
         bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons/\(plistName)")]
            .map { custody(of: $0.path) }
    }

    private static func custody(of path: String) -> BundlePathCustody {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return BundlePathCustody(path: path,
                                 ownerUID: (attributes?[.ownerAccountID] as? NSNumber)?.uint32Value,
                                 writableByUser: writable(path))
    }

    /// `access` failing is only a "no" when the error says the write itself is denied; any other error
    /// (missing path, I/O) leaves the answer unread.
    private static func writable(_ path: String) -> Bool? {
        if access(path, W_OK) == 0 { return true }
        switch errno {
        case EACCES, EPERM, EROFS: return false
        default:                   return nil
        }
    }
}

/// Honest, user-facing helper state — every state is visible/actionable (no silent no-ops).
public enum HelperUIState: Equatable, Sendable {
    case enabled                // ready
    case requiresApproval       // approve in Login Items & Extensions
    case notRegistered          // not registered
    case notFound               // packaging problem
    case needsManualReset       // macOS-26 fullPath-nil etc. survived a re-register → manual reset
    case signatureMismatch      // the bundled helper does NOT satisfy its codified DR (build/sign problem)
    case untrustedLocation      // this bundle is not root-owned and read-only → no register, no recycle

    /// Honest guidance shown to the owner. Never claims success it can't confirm.
    public var guidance: String {
        switch self {
        case .enabled:          return "Energy helper ready."
        case .requiresApproval: return "Approve the energy helper in System Settings → General → Login Items & Extensions."
        case .notRegistered:    return "Energy helper not registered yet."
        case .notFound:         return "Energy helper missing from the app bundle (packaging problem)."
        // QA round 1, wave D (ruled by the owner 2026-12-24): plain words on screen; the technical detail is
        // `logDetail`, which the launch log line carries.
        case .needsManualReset: return "The energy helper is stuck. Restart your Mac, then open Battery again."
        case .signatureMismatch: return "This copy of Battery wasn't built to run its energy helper. Reinstall Battery."
        case .untrustedLocation: return "Not the installed copy, so the energy helper is off. Open Battery from Applications."
        }
    }

    /// Wave E (VM live test 2026-12-24, F6): the popover banner's sentence, which must fit TWO lines at the banner's
    /// real width (pick 1C promised it; `BannerFitTests` measures every one). Where `guidance` is longer, this is its
    /// short form with the same meaning, and the banner's hover carries `guidance` in full. Settings keeps `guidance`.
    public var bannerText: String {
        switch self {
        case .requiresApproval:  return "Approve the energy helper in Login Items & Extensions."
        case .signatureMismatch: return "This copy of Battery can't run its energy helper. Reinstall Battery."
        case .untrustedLocation: return "Not the installed copy — the helper is off. Open the one in Applications."
        case .enabled, .notRegistered, .notFound, .needsManualReset: return guidance
        }
    }

    /// The technical detail for the log (never shown on screen): the reset command, the signing cause, the
    /// installer. nil where `guidance` already says everything.
    public var logDetail: String? {
        switch self {
        case .needsManualReset:  return "registration is stuck — run `sudo sfltool resetbtm` and reboot, then reopen the app"
        case .signatureMismatch: return "the bundled helper's signature does not match the expected identity/team — rebuild and re-sign the app"
        case .untrustedLocation: return "this bundle is not root-owned and read-only — install with scripts/install-release.sh and open it from /Applications"
        case .enabled, .requiresApproval, .notRegistered, .notFound: return nil
        }
    }

    /// #35 follow-up (the owner's pick B, 2026-12-25, `knowledge/35b-options.html` §2): the one Terminal command a stuck
    /// background-item list needs, shown selectable with a Copy button in Settings › General. nil = no command.
    public var resetCommand: String? {
        if case .needsManualReset = self { return "sudo sfltool resetbtm" }
        return nil
    }

    /// The banner's hover text where the screen sentence leaves out a fix the user may still need (wave D fix round 1,
    /// review M-5): the stuck helper's reset command, so it is reachable without the log. nil = the sentence is all.
    public var hoverDetail: String? {
        switch self {
        case .needsManualReset:
            return guidance + " If it's still stuck, the reset command is in Battery Settings › General."
        case .enabled, .requiresApproval, .notRegistered, .notFound, .signatureMismatch, .untrustedLocation: return nil
        }
    }

    /// Whether the app should open Login Items & Extensions to prompt approval.
    public var shouldOpenLoginItems: Bool { self == .requiresApproval }
}

/// QA round 1, D2: opening System Settings › Login Items on its own is behavioural, so it happens at
/// most ONCE per app version while the helper waits for approval (an approval in between re-arms it). After that the in-app banner (the
/// popover's helper line and Settings' "Open Login Items") carries the ask.
public enum LoginItemsAutoOpen {
    /// The version Login Items was last opened for, automatically. UserDefaults, the app's own domain.
    public static let defaultsKey = "helper.loginItemsAutoOpenedForVersion"

    /// Pure. An unread current version never opens: the record could not stop it repeating.
    public static func shouldOpen(state: HelperUIState, currentVersion: String?, lastOpenedVersion: String?) -> Bool {
        guard state.shouldOpenLoginItems, let currentVersion, !currentVersion.isEmpty else { return false }
        return lastOpenedVersion != currentVersion
    }

    /// An approved helper spends the record: a later reset back to requiresApproval opens it once again.
    public static func rearmIfEnabled(state: HelperUIState, defaults: UserDefaults) {
        if state == .enabled { defaults.removeObject(forKey: defaultsKey) }
    }

    /// Decide and record in one step: true means "open it now", and the version is already written.
    /// A stored value that is not a string reads as no record (it is the app's own key, so the next
    /// write replaces it).
    public static func claim(state: HelperUIState, currentVersion: String?, defaults: UserDefaults) -> Bool {
        rearmIfEnabled(state: state, defaults: defaults)
        let last = defaults.object(forKey: defaultsKey) as? String
        guard shouldOpen(state: state, currentVersion: currentVersion, lastOpenedVersion: last) else { return false }
        defaults.set(currentVersion, forKey: defaultsKey)
        return true
    }
}

/// sec-6b: whether to migrate away from an OLD (charge-era) helper registration.
public enum MigrationAction: Equatable, Sendable {
    case none            // clean install — nothing to migrate
    case migrateFromOld  // a live/stale old registration exists → notice + unregister it
}

public enum HelperRegistrar {

    /// Whether this is a Debug build, whose copy under `build/` belongs to the developer by design.
    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Pure: permit registration only when every path is read, root-owned and not writable by this
    /// user. A Debug build turns a refusal into a logged override.
    public static func registrationGate(_ entries: [BundlePathCustody], isDebugBuild: Bool) -> RegistrationGate {
        guard let reason = refusal(entries) else { return .permitted }
        return isDebugBuild ? .permittedDebugOverride(reason) : .refused(reason)
    }

    private static func refusal(_ entries: [BundlePathCustody]) -> String? {
        if entries.isEmpty { return "couldn't read who owns the app bundle" }
        if let e = entries.first(where: { $0.ownerUID == nil || $0.writableByUser == nil }) {
            return "couldn't read who owns \(e.path)"
        }
        if let e = entries.first(where: { $0.ownerUID != 0 }) { return "\(e.path) isn't owned by root" }
        if let e = entries.first(where: { $0.writableByUser == true }) {
            return "\(e.path) can be changed without an admin password"
        }
        return nil
    }

    /// Map a daemon status to the honest UI state.
    public static func uiState(for status: DaemonServiceStatus) -> HelperUIState {
        switch status {
        case .enabled:          return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered:    return .notRegistered
        case .notFound:         return .notFound
        }
    }

    /// sec-6b decision: migrate iff the OLD helper still holds a registration (enabled or awaiting
    /// approval). A clean install (notRegistered/notFound) needs no migration.
    public static func migrationAction(oldStatus: DaemonServiceStatus) -> MigrationAction {
        switch oldStatus {
        case .enabled, .requiresApproval: return .migrateFromOld
        case .notRegistered, .notFound:   return .none
        }
    }

    /// Register the fresh helper, driving `.notRegistered → .requiresApproval/.enabled`, with the
    /// macOS-26 `fullPath`-nil mitigation: if a `register()` does not advance the status, unregister +
    /// re-register ONCE (register/unregister is NOT idempotent); if it still does not advance, surface
    /// `.needsManualReset` (sfltool resetbtm + reboot). Never traps. Returns the final honest state.
    @discardableResult
    public static func ensureRegistered(_ service: DaemonService,
                                        logger: (String) -> Void = { _ in }) -> HelperUIState {
        switch service.statusValue {
        case .enabled:          return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound:
            do { try service.register() } catch { logger("register failed: \(error)") }
            switch service.statusValue {
            case .enabled:          return .enabled
            case .requiresApproval: return .requiresApproval
            case .notRegistered, .notFound:
                // macOS-26 ~0.2% fullPath-nil regression (register is not idempotent): re-register once.
                logger("registration did not advance — unregister + re-register (macOS-26 fullPath-nil mitigation)")
                try? service.unregister()
                do { try service.register() } catch { logger("re-register failed: \(error)") }
                switch service.statusValue {
                case .enabled:          return .enabled
                case .requiresApproval: return .requiresApproval
                case .notRegistered, .notFound: return .needsManualReset
                }
            }
        }
    }

    /// sec-6b orchestration: PREFLIGHT-validate the bundled helper against its codified DR (sec 6 —
    /// "the DR validated against the SMAppService registration": refuse to register a mis-signed /
    /// wrong-identity helper), then detect + clean up the OLD helper (one-time notice + unregister),
    /// then register the fresh one. Handles old-present (upgrade) and old-absent (clean install).
    /// R7: `registrationGate` is checked before all of it — a refused copy registers and unregisters
    /// nothing. It has no default, so a caller cannot register from anywhere by forgetting it.
    @discardableResult
    public static func migrateAndRegister(old: DaemonService,
                                          new: DaemonService,
                                          registrationGate: () -> RegistrationGate,
                                          validateNewBinary: () -> Bool = { true },
                                          onMigrationNotice: () -> Void,
                                          logger: (String) -> Void = { _ in }) -> HelperUIState {
        switch registrationGate() {
        case .permitted:
            break
        case .permittedDebugOverride(let reason):
            logger("DEBUG build: registering the helper from a copy that is not root-owned — \(reason)")
        case .refused(let reason):
            logger("registration refused: \(reason)")
            return .untrustedLocation
        }
        guard validateNewBinary() else {
            logger("registration PREFLIGHT failed: the bundled helper does not satisfy its codified DR — refusing to register")
            return .signatureMismatch
        }
        if migrationAction(oldStatus: old.statusValue) == .migrateFromOld {
            onMigrationNotice()                       // one-time honest notice (caller dedupes)
            do { try old.unregister(); logger("migration: unregistered the old SMC helper") }
            catch { logger("migration: old-helper unregister failed (will rely on fresh identity): \(error)") }
        }
        return ensureRegistered(new, logger: logger)
    }
}
