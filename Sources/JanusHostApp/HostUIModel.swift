import AppKit
import CoreGraphics
import Darwin
import Foundation
import JanusCapabilityAX
import JanusCapabilityCapture
import JanusCapabilityTCC
import JanusHostCore
import JanusPolicy
import JanusProtocol
import Observation
import ServiceManagement

enum JanusOperationDisplay {
    struct Choice: Identifiable {
        let id: String
        let title: String
        let defaultEnabled: Bool
    }

    static let allOperations: [Choice] = [
        Choice(id: JanusOperation.testWindowTitle, title: "Window Title", defaultEnabled: true),
        Choice(id: JanusOperation.axTree, title: "Accessibility Tree", defaultEnabled: true),
        Choice(id: JanusOperation.windowsList, title: "Windows List", defaultEnabled: true),
        Choice(id: JanusOperation.capture, title: "Screen Capture", defaultEnabled: true),
        Choice(id: JanusOperation.appleEventsQuery, title: "Apple Events Query", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceRead, title: "Workspace Read", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceWrite, title: "Workspace Write", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceList, title: "Workspace List", defaultEnabled: false),
        Choice(id: JanusOperation.workspaceStat, title: "Workspace Stat", defaultEnabled: false),
        Choice(id: JanusOperation.inputSend, title: "Synthetic Input", defaultEnabled: false),
    ]

    private static let hostOperationTitles: [String: String] = [
        JanusOperation.tccInspect: "TCC Inspect",
        JanusOperation.tccOrphans: "TCC Orphans",
        JanusOperation.tccReset: "TCC Reset",
        JanusOperation.elevationGrant: "Elevation Grant",
        JanusOperation.elevationStatus: "Elevation Status",
        JanusOperation.elevationRevoke: "Elevation Revoke",
    ]

    private static let titlesByID: [String: String] = Dictionary(
        uniqueKeysWithValues: allOperations.map { ($0.id, $0.title) }
    ).merging(hostOperationTitles) { current, _ in current }

    static func title(for wireOperation: String) -> String {
        if let mapped = titlesByID[wireOperation] {
            return mapped
        }
        return wireOperation
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

private final class ExpiryObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func replace(with next: Task<Void, Never>?) {
        let previous = lock.withLock {
            let old = task
            task = next
            return old
        }
        previous?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}

@MainActor
@Observable
final class HostUIModel {
    struct FeedbackMessage: Equatable {
        let text: String
        let isError: Bool
    }

    struct StagedTOTPEnrollment: Equatable {
        let secretData: Data
        let secretBase32: String
        let otpauthURI: String
    }

    @ObservationIgnored let runtime: JanusHostRuntime?
    @ObservationIgnored let startupError: String?
    @ObservationIgnored let allowlistPath: String
    @ObservationIgnored let socketPath: String
    @ObservationIgnored let auditLogPath: String
    @ObservationIgnored let tccFixtureDBPath: String?
    @ObservationIgnored private let expiryObserverBox = ExpiryObserverBox()

    private(set) var health: HealthReport?
    private(set) var allowlistStatus: AllowlistFileStore.FileStatus
    private(set) var agentReport: AgentServiceManager.StatusReport
    private(set) var axGranted: Bool
    private(set) var sckGranted: Bool
    private(set) var postEventGranted: Bool
    private(set) var fdaGranted: Bool
    private(set) var elevationStatus: ElevationStatusResult
    private(set) var tccInspectResult: TCCInspectResult?
    private(set) var isScanningTCC: Bool = false
    private(set) var isResettingTCC: Bool = false
    var policyFeedback: FeedbackMessage?
    var agentFeedback: FeedbackMessage?
    var tccFeedback: FeedbackMessage?
    var elevationFeedback: FeedbackMessage?

    init(runtime: JanusHostRuntime?, startupError: String?, options: DaemonOptions) {
        self.runtime = runtime
        self.startupError = startupError
        self.allowlistPath = options.allowlistPath
        self.socketPath = options.socketPath
        self.auditLogPath = options.auditLogPath
        self.tccFixtureDBPath = options.tccFixtureDBPath
        self.health = runtime?.buildHealthReport()
        self.allowlistStatus = AllowlistFileStore.inspect(at: options.allowlistPath)
        self.agentReport = AgentServiceManager.statusReport()
        self.axGranted = AXHelpers.isAccessibilityTrusted()
        self.sckGranted = CaptureCapabilityProvider.isScreenCaptureGranted()
        self.postEventGranted = CGPreflightPostEventAccess()
        self.fdaGranted = FullDiskAccessProbe().isGranted()
        self.elevationStatus = runtime?.elevationStatusSnapshot() ?? ElevationStatusResult(
            totpEnrolled: false,
            lockedOut: false,
            lockoutRemainingSeconds: 0,
            activeLeases: []
        )

        if let runtime {
            runtime.onElevationStateChanged = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshElevationState()
                }
            }
            startElevationExpiryObserver()
        }
    }

    deinit {
        expiryObserverBox.cancel()
    }

    private func startElevationExpiryObserver() {
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let pollSeconds = self.activeElevationLeaseCount > 0
                    ? JanusHostTokens.elevationActivePollSeconds
                    : JanusHostTokens.elevationIdlePollSeconds
                try? await Task.sleep(for: .seconds(pollSeconds))
                guard !Task.isCancelled else { return }
                self.refreshElevationState()
            }
        }
        expiryObserverBox.replace(with: task)
    }

    func refreshElevationState() {
        guard let runtime else { return }
        let nextElevation = runtime.elevationStatusSnapshot()
        if elevationStatus != nextElevation {
            elevationStatus = nextElevation
            health = runtime.buildHealthReport()
        }
    }

    var isTCCFixtureMode: Bool {
        tccFixtureDBPath != nil
    }

    var canScanTCC: Bool {
        fdaGranted || isTCCFixtureMode
    }

    var activeElevationLeaseCount: Int {
        elevationStatus.activeLeases.count
    }

    var hasActiveTCCResetLease: Bool {
        elevationStatus.activeLeases.contains { $0.scope == JanusOperation.tccReset }
    }

    var activeTargets: [AllowlistTarget] {
        if let runtime {
            return runtime.allowlist.targets
        }
        return allowlistStatus.config?.targets ?? []
    }

    var activePolicyVersion: String {
        if let runtime {
            return runtime.allowlist.policyVersion
        }
        return allowlistStatus.config?.policyVersion ?? "—"
    }

    var menuBarStatusText: String {
        if let startupError {
            return "Error: \(startupError)"
        }
        guard let health else {
            return "Initializing…"
        }
        let targetCount = health.targetIds.count
        let noun = targetCount == 1 ? "target" : "targets"
        let leaseCount = elevationStatus.activeLeases.count
        let degraded = health.status == "degraded" || !health.openBreakers.isEmpty
        if leaseCount > 0 {
            let prefix = degraded ? "Degraded · Elevated" : "Elevated"
            return "\(prefix) (\(leaseCount) active) · \(targetCount) \(noun)"
        }
        if degraded {
            return "Degraded · \(targetCount) \(noun)"
        }
        return "Running · \(targetCount) \(noun)"
    }

    var launchAgentDisplayStatus: String {
        Self.humanizeAgentStatus(agentReport.status)
    }

    static func humanizeAgentStatus(_ raw: String) -> String {
        switch raw {
        case "enabled":
            return "Enabled"
        case "requires_approval":
            return "Requires Approval"
        case "not_registered":
            return "Not Registered"
        case "not_found":
            return "Not Found"
        case "unsupported":
            return "Unsupported"
        default:
            return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    func refresh() {
        health = runtime?.buildHealthReport()

        let nextAllowlist = AllowlistFileStore.inspect(at: allowlistPath)
        if allowlistStatus != nextAllowlist {
            allowlistStatus = nextAllowlist
        }

        let nextAgent = AgentServiceManager.statusReport()
        if agentReport != nextAgent {
            agentReport = nextAgent
        }

        let nextAX = AXHelpers.isAccessibilityTrusted()
        if axGranted != nextAX {
            axGranted = nextAX
        }

        let nextSCK = CaptureCapabilityProvider.isScreenCaptureGranted()
        if sckGranted != nextSCK {
            sckGranted = nextSCK
        }

        let nextPostEvent = CGPreflightPostEventAccess()
        if postEventGranted != nextPostEvent {
            postEventGranted = nextPostEvent
        }

        let previousFDA = fdaGranted
        let nextFDA = FullDiskAccessProbe().isGranted()
        if fdaGranted != nextFDA {
            fdaGranted = nextFDA
        }
        if !previousFDA && nextFDA {
            refreshTCCScan()
        } else if !nextFDA && !isTCCFixtureMode && tccInspectResult != nil {
            tccInspectResult = nil
        }

        if let runtime {
            let nextElevation = runtime.elevationStatusSnapshot()
            if elevationStatus != nextElevation {
                elevationStatus = nextElevation
            }
        }
    }

    // MARK: - TCC Cleaner Actions

    func scanTCCIfNeeded() {
        guard canScanTCC else {
            tccInspectResult = nil
            return
        }
        if tccInspectResult == nil {
            refreshTCCScan()
        }
    }

    func refreshTCCScan() {
        guard canScanTCC else {
            tccInspectResult = nil
            return
        }
        guard !isScanningTCC else { return }
        isScanningTCC = true
        let fixturePath = tccFixtureDBPath
        let currentFDA = fdaGranted

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                let reader: TCCDatabaseReader
                if let fixturePath {
                    reader = TCCDatabaseReader(sources: [
                        TCCDatabaseSource(scope: "user", path: fixturePath),
                    ])
                } else {
                    reader = TCCDatabaseReader()
                }
                return reader.inspect(fdaGranted: fixturePath != nil || currentFDA, orphansOnly: false)
            }.value

            self.tccInspectResult = result
            self.isScanningTCC = false
        }
    }

    /// Executes a single-target TCC reset after verifying an active elevation lease or 6-digit TOTP code.
    /// Returns `nil` on success, or an error description on failure.
    func performTCCReset(entry: TCCEntry, totpCode: String?) async -> String? {
        guard entry.resetSupported else {
            return "Single-target CLI reset is unavailable for this entry; use System Settings."
        }
        guard let runtime else {
            return "Host runtime is unavailable."
        }
        if isResettingTCC {
            return "Another TCC reset is currently in progress."
        }

        guard runtime.isTOTPEnrolled() else {
            refresh()
            return "Step-up TOTP authentication is not enrolled yet."
        }
        if runtime.totpVerifier.isLockedOut() {
            let remaining = runtime.totpVerifier.lockoutRemainingSeconds()
            refresh()
            return "Step-Up Auth is locked out for \(remaining)s."
        }

        var authorized = runtime.leaseStore.hasActiveLease(for: JanusOperation.tccReset)
        if !authorized {
            guard let rawCode = totpCode?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawCode.isEmpty else {
                refresh()
                return "An active elevation lease or 6-digit TOTP code is required."
            }
            guard let secret = (try? runtime.totpStore?.loadSeed()) ?? nil else {
                refresh()
                return "Unable to load TOTP secret from Keychain."
            }
            switch runtime.totpVerifier.verify(code: rawCode, secret: secret) {
            case .valid:
                authorized = true
            case .invalidCode(let remainingAttempts):
                refresh()
                return "Invalid TOTP code (\(remainingAttempts) attempts remaining before lockout)."
            case .replayed:
                return "That TOTP code was already used. Wait for the next 30-second code."
            case .lockedOut(let retryAfterSeconds):
                refresh()
                return "Too many failed attempts. Locked out for \(retryAfterSeconds)s."
            }
        }

        guard authorized else {
            return "Step-up verification failed."
        }

        if isTCCFixtureMode {
            let message = "Fixture preview: step-up verified for \(entry.client) (host TCC.db unchanged)."
            tccFeedback = FeedbackMessage(text: message, isError: false)
            refresh()
            return nil
        }

        isResettingTCC = true
        defer { isResettingTCC = false }

        let service = entry.service
        let client = entry.client
        let startNs = DispatchTime.now().uptimeNanoseconds

        enum ResetOutcome: Sendable {
            case finished(reset: Bool, exitCode: Int32, method: String)
            case manual(String)
            case failed(String)
        }

        let outcome: ResetOutcome = await Task.detached(priority: .userInitiated) {
            do {
                let plan = try TCCResetCommandBuilder.planReset(service: service, client: client)
                switch plan {
                case .manualRequired(_, _, let paneURL):
                    return .manual(paneURL)
                case .tccutil(_, _, let argv):
                    let status = try TCCResetCommandBuilder.executeTCCUtil(
                        argv: argv,
                        deadline: .now() + .seconds(5)
                    )
                    return .finished(reset: status == 0, exitCode: status, method: "tccutil")
                }
            } catch let capErr as CapabilityError {
                return .failed(capErr.error.detailCode ?? capErr.error.code.rawValue)
            } catch {
                return .failed("tcc_reset_failed")
            }
        }.value

        let durationMs = Int((DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000)
        let auditResultCode: String
        switch outcome {
        case .finished(let reset, _, _):
            auditResultCode = reset ? "OK" : "INTERNAL_ERROR"
        case .manual:
            auditResultCode = "INVALID_REQUEST"
        case .failed(let detail):
            if detail == "tccutil_timeout" {
                auditResultCode = "DEADLINE_EXCEEDED"
            } else if detail == "tcc_service_not_allowlisted" {
                auditResultCode = "POLICY_DENIED"
            } else {
                auditResultCode = "INTERNAL_ERROR"
            }
        }

        let record = AuditRecord(
            requestId: "ui-\(UUID().uuidString.lowercased())",
            peerBundle: "com.lixiaolai.janus.host",
            peerUID: UInt32(getuid()),
            operation: JanusOperation.tccReset,
            durationMs: max(0, durationMs),
            resultCode: auditResultCode,
            policyVersion: activePolicyVersion,
            attributionId: nil
        )
        do {
            try runtime.auditLog.append(record)
        } catch {
            let msg = "Audit log write failed (audit_write_failed)."
            tccFeedback = FeedbackMessage(text: msg, isError: true)
            refresh()
            return msg
        }

        switch outcome {
        case .finished(let reset, let exitCode, _):
            if reset {
                tccFeedback = FeedbackMessage(
                    text: "Reset \(entry.service) for \(entry.client).",
                    isError: false
                )
                refreshTCCScan()
                refresh()
                return nil
            } else {
                let msg = "tccutil exited with status \(exitCode) for \(entry.client)."
                tccFeedback = FeedbackMessage(text: msg, isError: true)
                refresh()
                return msg
            }
        case .manual:
            let msg = "Entry requires manual reset in System Settings."
            tccFeedback = FeedbackMessage(text: msg, isError: true)
            refresh()
            return msg
        case .failed(let detail):
            let msg = "Reset failed (\(detail))."
            tccFeedback = FeedbackMessage(text: msg, isError: true)
            refresh()
            return msg
        }
    }

    // MARK: - Step-Up TOTP & Elevation Lease Actions

    func prepareTOTPEnrollment() -> StagedTOTPEnrollment {
        let secret = TOTPEngine.generateSecret()
        let base32 = TOTPEngine.base32Encode(secret)
        let uri = TOTPEngine.otpauthURI(secretBase32: base32, account: "host", issuer: "Janus")
        return StagedTOTPEnrollment(secretData: secret, secretBase32: base32, otpauthURI: uri)
    }

    /// Verifies the user's 6-digit confirmation code against the staged secret before saving to Keychain.
    /// Cancelling the sheet discards the staged secret without modifying Keychain or existing leases.
    func confirmTOTPEnrollment(
        _ staged: StagedTOTPEnrollment,
        verificationCode: String
    ) -> String? {
        guard let runtime, let store = runtime.totpStore else {
            return "Keychain TOTP store is unavailable."
        }
        let trimmed = verificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TOTPEngine.isValidCodeFormat(trimmed) else {
            return "Enter a valid 6-digit code from your authenticator app."
        }

        guard let matchedStep = runtime.totpVerifier.verifyEnrollmentCode(
            code: trimmed,
            secret: staged.secretData
        ) else {
            return "Verification code did not match. Check device time and re-enter the current 6-digit code."
        }

        do {
            try store.saveSeed(staged.secretData)
            runtime.totpVerifier.reset(lastAcceptedStep: matchedStep)
            _ = runtime.revokeAllElevationLeases()
            elevationFeedback = FeedbackMessage(
                text: "TOTP step-up authentication enrolled in Keychain.",
                isError: false
            )
            refresh()
            return nil
        } catch {
            return "Failed to store TOTP secret in Keychain (\(String(describing: error)))."
        }
    }

    func unenrollTOTP() {
        guard let runtime else {
            elevationFeedback = FeedbackMessage(text: "Host runtime is unavailable.", isError: true)
            return
        }
        do {
            try runtime.unenrollTOTP()
            elevationFeedback = FeedbackMessage(
                text: "Removed TOTP enrollment and revoked all active elevation leases.",
                isError: false
            )
        } catch {
            elevationFeedback = FeedbackMessage(
                text: "Failed to remove TOTP enrollment (\(String(describing: error))).",
                isError: true
            )
        }
        refresh()
    }

    func grantElevationLease(
        totpCode: String,
        durationSeconds: Int = ElevationLeaseStore.defaultDurationSeconds
    ) -> String? {
        guard let runtime else {
            return "Host runtime is unavailable."
        }
        guard runtime.isTOTPEnrolled() else {
            refresh()
            return "Enroll TOTP before granting an elevation lease."
        }
        if runtime.totpVerifier.isLockedOut() {
            let remaining = runtime.totpVerifier.lockoutRemainingSeconds()
            refresh()
            return "Step-Up Auth is locked out for \(remaining)s."
        }
        let trimmed = totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TOTPEngine.isValidCodeFormat(trimmed) else {
            return "Enter a valid 6-digit TOTP code."
        }
        guard let secret = (try? runtime.totpStore?.loadSeed()) ?? nil else {
            return "Unable to load TOTP secret from Keychain."
        }

        switch runtime.totpVerifier.verify(code: trimmed, secret: secret) {
        case .valid:
            do {
                let lease = try runtime.leaseStore.grant(
                    scope: JanusOperation.tccReset,
                    durationSeconds: durationSeconds
                )
                elevationFeedback = FeedbackMessage(
                    text: "Granted \(lease.remainingSeconds)s elevation lease for TCC Reset.",
                    isError: false
                )
                refresh()
                return nil
            } catch {
                return "Failed to grant elevation lease (\(String(describing: error)))."
            }
        case .invalidCode(let remainingAttempts):
            refresh()
            return "Invalid TOTP code (\(remainingAttempts) attempts remaining before lockout)."
        case .replayed:
            return "That TOTP code was already used. Wait for the next 30-second code."
        case .lockedOut(let retryAfterSeconds):
            refresh()
            return "Too many failed attempts. Locked out for \(retryAfterSeconds)s."
        }
    }

    func revokeLease(id leaseId: String) {
        let removed = runtime?.revokeElevationLease(id: leaseId) ?? false
        if removed {
            elevationFeedback = FeedbackMessage(
                text: "Revoked elevation lease.",
                isError: false
            )
        }
        refresh()
    }

    func revokeAllLeases() {
        let count = runtime?.revokeAllElevationLeases() ?? 0
        let noun = count == 1 ? "lease" : "leases"
        elevationFeedback = FeedbackMessage(
            text: count == 0 ? "No active elevation leases to revoke." : "Revoked \(count) active elevation \(noun).",
            isError: false
        )
        refresh()
    }

    // MARK: - Policy & Allowlist Actions

    func reloadPolicy() {
        do {
            if let runtime {
                try runtime.reloadAllowlist(from: allowlistPath)
                let count = runtime.allowlist.targets.count
                let noun = count == 1 ? "target" : "targets"
                policyFeedback = FeedbackMessage(
                    text: "Policy reloaded (\(count) \(noun)).",
                    isError: false
                )
            } else {
                let loaded = try AllowlistLoader.load(from: allowlistPath)
                let count = loaded.targets.count
                let noun = count == 1 ? "target" : "targets"
                policyFeedback = FeedbackMessage(
                    text: "Validated allowlist (\(count) \(noun)).",
                    isError: false
                )
            }
        } catch {
            policyFeedback = FeedbackMessage(
                text: AllowlistFileStore.describeError(error),
                isError: true
            )
        }
        refresh()
    }

    func createStarterAllowlist() {
        do {
            _ = try AllowlistFileStore.writeStarterAllowlist(to: allowlistPath)
            try runtime?.reloadAllowlist(from: allowlistPath)
            policyFeedback = FeedbackMessage(
                text: "Created 0600 starter allowlist and reloaded policy.",
                isError: false
            )
        } catch {
            policyFeedback = FeedbackMessage(
                text: AllowlistFileStore.describeError(error),
                isError: true
            )
        }
        refresh()
    }

    func addTarget(_ target: AllowlistTarget) throws {
        let updated = try AllowlistFileStore.addTarget(target, to: allowlistPath)
        try runtime?.reloadAllowlist(from: allowlistPath)
        let count = updated.targets.count
        let noun = count == 1 ? "target" : "targets"
        policyFeedback = FeedbackMessage(
            text: "Added target \"\(target.id)\" (\(count) \(noun) active).",
            isError: false
        )
        refresh()
    }

    func revealAllowlistInFinder() {
        let fileManager = FileManager.default
        let fileURL = URL(fileURLWithPath: allowlistPath)
        if fileManager.fileExists(atPath: allowlistPath) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        let parentURL = fileURL.deletingLastPathComponent()
        if fileManager.fileExists(atPath: parentURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([parentURL])
            policyFeedback = FeedbackMessage(
                text: "Allowlist file does not exist yet; opened parent folder.",
                isError: false
            )
            return
        }
        policyFeedback = FeedbackMessage(
            text: "Allowlist path does not exist yet. Create a starter allowlist first.",
            isError: true
        )
    }

    // MARK: - LaunchAgent Actions

    func registerAgent() {
        let outcome = AgentServiceManager.register()
        agentReport = outcome.report
        if outcome.ok {
            agentFeedback = FeedbackMessage(
                text: "LaunchAgent status: \(Self.humanizeAgentStatus(outcome.report.status)).",
                isError: false
            )
        } else {
            agentFeedback = FeedbackMessage(
                text: outcome.report.error ?? "Failed to register LaunchAgent.",
                isError: true
            )
        }
    }

    func unregisterAgent() {
        let outcome = AgentServiceManager.unregister()
        agentReport = outcome.report
        if outcome.ok {
            agentFeedback = FeedbackMessage(
                text: "LaunchAgent unregistered.",
                isError: false
            )
        } else {
            agentFeedback = FeedbackMessage(
                text: outcome.report.error ?? "Failed to unregister LaunchAgent.",
                isError: true
            )
        }
    }

    static func systemSettingsURL(anchor: String) -> URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
