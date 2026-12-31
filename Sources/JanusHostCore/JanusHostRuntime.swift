import Darwin
import Foundation
import JanusPolicy
import JanusProtocol
import JanusTransport

/// Core Janus host orchestrator implementing the fixed security pipeline:
/// `Auth -> Validate -> Policy -> Session/TCC Preflight -> Admission/CB -> Per-PID Queue -> Late-Result Discard -> Audit -> Reply`.
public final class JanusHostRuntime: @unchecked Sendable {
    public let hostVersion: String
    public let socketPath: String
    private let allowlistLock = NSLock()
    private var _allowlist: AllowlistConfig
    public var allowlist: AllowlistConfig {
        allowlistLock.withLock { _allowlist }
    }
    public let auditLog: AuditLog
    public let registry: CapabilityRegistry
    public let circuitBreakers: CircuitBreakerRegistry
    public let workerPool: PerPIDWorkerPool
    public let sessionProvider: any SessionStateProviding
    public let totpStore: (any TOTPSeedStoring)?
    public let totpVerifier: TOTPVerifier
    public let leaseStore: ElevationLeaseStore

    private let elevationCallbackLock = NSLock()
    private var _onElevationStateChanged: (@Sendable () -> Void)?
    /// Invoked whenever elevation state mutates (enrollment, unenrollment, grant, or revoke).
    public var onElevationStateChanged: (@Sendable () -> Void)? {
        get { elevationCallbackLock.withLock { _onElevationStateChanged } }
        set { elevationCallbackLock.withLock { _onElevationStateChanged = newValue } }
    }

    public static let syntheticHostTargetID = "__host__"
    public static let syntheticHostTarget = AllowlistTarget(
        id: syntheticHostTargetID,
        bundleIdentifier: "com.lixiaolai.janus.host",
        allowedOperations: []
    )

    public static let elevationDescriptors: [CapabilityDescriptor] = [
        CapabilityDescriptor(
            name: JanusOperation.elevationGrant,
            requiredService: nil,
            readOnly: false,
            maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
        ),
        CapabilityDescriptor(
            name: JanusOperation.elevationStatus,
            requiredService: nil,
            readOnly: true,
            maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
        ),
        CapabilityDescriptor(
            name: JanusOperation.elevationRevoke,
            requiredService: nil,
            readOnly: false,
            maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
        ),
    ]

    private let server: UnixSocketServer
    private let startUptimeMs: Int64

    public init(
        hostVersion: String = JanusVersion.current,
        socketPath: String = JanusSocketPath.defaultPath,
        allowlist: AllowlistConfig,
        auditLog: AuditLog,
        authenticator: any PeerAuthenticator,
        registry: CapabilityRegistry,
        sessionProvider: any SessionStateProviding = StaticSessionStateProvider(.guiAbsent),
        circuitBreakers: CircuitBreakerRegistry = CircuitBreakerRegistry(),
        workerPool: PerPIDWorkerPool = PerPIDWorkerPool(),
        totpStore: (any TOTPSeedStoring)? = nil,
        totpVerifier: TOTPVerifier = TOTPVerifier(),
        leaseStore: ElevationLeaseStore = ElevationLeaseStore()
    ) {
        self.hostVersion = hostVersion
        self.socketPath = socketPath
        self._allowlist = allowlist
        self.auditLog = auditLog
        self.registry = registry
        self.sessionProvider = sessionProvider
        self.circuitBreakers = circuitBreakers
        self.workerPool = workerPool
        self.totpStore = totpStore
        self.totpVerifier = totpVerifier
        self.leaseStore = leaseStore
        self.startUptimeMs = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)

        var capturedServer: UnixSocketServer!
        let runtimeBox = RuntimeBox()
        capturedServer = UnixSocketServer(
            socketPath: socketPath,
            authenticator: authenticator,
            controlHandler: { request, peer, reply in
                runtimeBox.runtime?.handleControlRequest(request, peer: peer, reply: reply)
            },
            workerHandler: { request, peer, reply in
                runtimeBox.runtime?.handleWorkerRequest(request, peer: peer, reply: reply)
            }
        )
        self.server = capturedServer
        runtimeBox.runtime = self
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    /// Atomically reloads the allowlist from disk. Preserves the prior config on any load/validation error.
    public func reloadAllowlist(from path: String) throws {
        let updated = try AllowlistLoader.load(from: path)
        replaceAllowlist(updated)
    }

    /// Thread-safely swaps the active allowlist configuration.
    public func replaceAllowlist(_ config: AllowlistConfig) {
        allowlistLock.withLock {
            _allowlist = config
        }
    }

    public func isTOTPEnrolled() -> Bool {
        totpStore?.hasSeed() ?? false
    }

    /// Generates and persists a new TOTP secret for local host enrollment UI.
    /// Resets replay/lockout counters and revokes existing leases. Never log or send via RPC.
    public func enrollTOTP(
        account: String = "host",
        issuer: String = "Janus"
    ) throws -> (secretBase32: String, otpauthURI: String) {
        guard let totpStore else {
            throw JanusError(code: .internalError, detailCode: "totp_store_unavailable")
        }
        let secret = TOTPEngine.generateSecret()
        try totpStore.saveSeed(secret)
        totpVerifier.reset()
        _ = leaseStore.revokeAll()
        let base32 = TOTPEngine.base32Encode(secret)
        let uri = TOTPEngine.otpauthURI(secretBase32: base32, account: account, issuer: issuer)
        notifyElevationStateChanged()
        return (base32, uri)
    }

    public func unenrollTOTP() throws {
        guard let totpStore else {
            throw JanusError(code: .internalError, detailCode: "totp_store_unavailable")
        }
        try totpStore.deleteSeed()
        totpVerifier.reset()
        _ = leaseStore.revokeAll()
        notifyElevationStateChanged()
    }

    public func elevationStatusSnapshot() -> ElevationStatusResult {
        leaseStore.statusSnapshot(
            totpEnrolled: isTOTPEnrolled(),
            lockedOut: totpVerifier.isLockedOut(),
            lockoutRemainingSeconds: totpVerifier.lockoutRemainingSeconds()
        )
    }

    @discardableResult
    public func revokeElevationLease(id leaseId: String) -> Bool {
        let removed = leaseStore.revoke(leaseId: leaseId)
        if removed {
            notifyElevationStateChanged()
        }
        return removed
    }

    @discardableResult
    public func revokeAllElevationLeases() -> Int {
        let count = leaseStore.revokeAll()
        if count > 0 {
            notifyElevationStateChanged()
        }
        return count
    }

    private func notifyElevationStateChanged() {
        onElevationStateChanged?()
    }

    public func buildHealthReport() -> HealthReport {
        let activeAllowlist = allowlist
        let open = circuitBreakers.openBreakers()
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000.0)
        let readiness = buildReadinessReport(openBreakers: open)
        let targetIds = Array(Set(activeAllowlist.targets.map(\.id))).sorted()
        return HealthReport(
            status: open.isEmpty ? "ok" : "degraded",
            hostVersion: hostVersion,
            policyVersion: activeAllowlist.policyVersion,
            uptimeMs: max(0, nowMs - startUptimeMs),
            openBreakers: open,
            readiness: readiness,
            targetIds: targetIds,
            totpEnrolled: isTOTPEnrolled(),
            activeElevationLeases: leaseStore.activeCount()
        )
    }

    public func buildReadinessReport(openBreakers: [String]? = nil) -> ReadinessReport {
        let session = sessionProvider.currentSessionState()
        let open = openBreakers ?? circuitBreakers.openBreakers()

        var degradedOps = Set<String>()
        var hasLegacyOpenBreaker = false
        for key in open {
            if let sep = key.range(of: "::") {
                degradedOps.insert(String(key[sep.upperBound...]))
            } else {
                hasLegacyOpenBreaker = true
            }
        }

        var permissions: [String: String] = [:]
        var axTrust: UInt64 = TCCState.unknown.rawValue
        var sckState: UInt64 = TCCState.unknown.rawValue
        var hasAXProvider = false
        var hasSCKProvider = false

        var capStatuses: [CapabilityStatus] = []
        for provider in registry.allProviders() {
            let desc = provider.descriptor
            let pre = provider.preflight()
            let isPerTargetAutomation = pre.state == .unknown && pre.detailCode == "per_target_automation_only"
            if let svc = desc.requiredService {
                permissions[svc] = isPerTargetAutomation ? "per_target" : pre.state.wireName
                if svc == "Accessibility" {
                    hasAXProvider = true
                    axTrust = pre.state.rawValue
                } else if svc == "ScreenCapture" {
                    hasSCKProvider = true
                    sckState = pre.state.rawValue
                }
            }
            let isCapDegraded = hasLegacyOpenBreaker || degradedOps.contains(desc.name)
            let status: String
            if isCapDegraded {
                status = "degraded"
            } else if session != .unlockedAqua && provider.requiresAquaSession {
                status = "unavailable"
            } else if isPerTargetAutomation {
                status = "per_target"
            } else {
                switch pre.state {
                case .granted: status = "ready"
                case .required, .unknown: status = "permission_required"
                case .expiring, .pickerStalled: status = "expiring"
                }
            }
            capStatuses.append(CapabilityStatus(
                name: desc.name,
                status: status,
                requiredService: desc.requiredService,
                readOnly: desc.readOnly
            ))
        }
        if !hasAXProvider { axTrust = 0 }
        if !hasSCKProvider { sckState = TCCState.unknown.rawValue }

        let eval = ReadinessEvaluator.evaluate(
            sessionState: session.rawValue,
            axTrust: axTrust,
            sckState: sckState,
            openBreakers: 0
        )
        let evalState = ReadinessState(rawValue: eval.state) ?? .guiAbsent
        let reconciledCaps = capStatuses.map { cap -> CapabilityStatus in
            let requiresAqua = registry.provider(for: cap.name)?.requiresAquaSession ?? true
            if hasLegacyOpenBreaker || degradedOps.contains(cap.name) {
                return CapabilityStatus(name: cap.name, status: "degraded", requiredService: cap.requiredService, readOnly: cap.readOnly)
            }
            if (evalState == .guiAbsent || evalState == .sessionLocked) && requiresAqua {
                return CapabilityStatus(name: cap.name, status: "unavailable", requiredService: cap.requiredService, readOnly: cap.readOnly)
            }
            if cap.requiredService == "Accessibility" && !eval.readyForAX {
                return CapabilityStatus(name: cap.name, status: "permission_required", requiredService: cap.requiredService, readOnly: cap.readOnly)
            }
            if cap.requiredService == "ScreenCapture" && !eval.readyForCapture {
                let sckStatus = (sckState == TCCState.expiring.rawValue || sckState == TCCState.pickerStalled.rawValue) ? "expiring" : "permission_required"
                return CapabilityStatus(name: cap.name, status: sckStatus, requiredService: cap.requiredService, readOnly: cap.readOnly)
            }
            return cap
        }

        return ReadinessReport(
            sessionState: session.wireName,
            permissions: permissions,
            capabilities: reconciledCaps
        )
    }

    // MARK: - Request Pipelines (directly callable by unit tests as well)

    public func handleControlRequest(
        _ request: JanusRequest,
        peer: PeerIdentity,
        reply: @escaping @Sendable (ServerReply) -> Void
    ) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let activeAllowlist = allowlist
        let opKind = JanusOperation.opKind(for: request.operation)
        let reqValid: UInt64 = isRequestSchemaValid(request) ? 1 : 0
        let policy = PolicyEngine.evaluate(
            peerOK: peer.requirementMatched ? 1 : 0,
            reqValid: reqValid,
            opKind: opKind,
            targetAllowed: 0,
            sessionState: sessionProvider.currentSessionState().rawValue,
            tccState: TCCState.unknown.rawValue
        )
        guard policy.allowed, policy.controlLane else {
            let code = policy.janusErrorCode ?? .policyDenied
            let err = JanusError(code: code, detailCode: "control_policy_denied")
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), reply: reply)
            return
        }

        let attributionId: String?
        switch verifyAttributionToken(for: request, allowlist: activeAllowlist) {
        case .success(let tokenID):
            attributionId = tokenID
        case .failure(let err):
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), reply: reply)
            return
        }

        let payload: JanusPayload
        switch request.operation {
        case JanusOperation.health:
            payload = .health(buildHealthReport())
        case JanusOperation.capabilitiesList:
            var byName: [String: CapabilityDescriptor] = [:]
            for desc in registry.descriptors() {
                byName[desc.name] = desc
            }
            for desc in Self.elevationDescriptors where byName[desc.name] == nil {
                byName[desc.name] = desc
            }
            payload = .capabilities(byName.values.sorted { $0.name < $1.name })
        default:
            let err = JanusError(code: .policyDenied, detailCode: "unknown_control_op")
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
            return
        }

        finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .success(
            requestId: request.requestId,
            operation: request.operation,
            policyVersion: activeAllowlist.policyVersion,
            durationMs: elapsedMs(since: startNs),
            payload: payload
        ), attributionId: attributionId, reply: reply)
    }

    public func handleWorkerRequest(
        _ request: JanusRequest,
        peer: PeerIdentity,
        reply: @escaping @Sendable (ServerReply) -> Void
    ) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let activeAllowlist = allowlist
        let opKind = JanusOperation.opKind(for: request.operation)

        // Step 1: Schema validation + peer check + known operation check
        let reqValid: UInt64 = isRequestSchemaValid(request) ? 1 : 0
        let initialPolicy = PolicyEngine.evaluate(
            peerOK: peer.requirementMatched ? 1 : 0,
            reqValid: reqValid,
            opKind: opKind,
            targetAllowed: 1,
            sessionState: SessionState.unlockedAqua.rawValue,
            tccState: TCCState.granted.rawValue
        )
        guard initialPolicy.allowed else {
            let err = JanusError(code: initialPolicy.janusErrorCode ?? .invalidRequest, detailCode: "initial_policy_denied")
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), reply: reply)
            return
        }

        // Step 1b: Optional out-of-band attribution token check (audit correlation only)
        let attributionId: String?
        switch verifyAttributionToken(for: request, allowlist: activeAllowlist) {
        case .success(let tokenID):
            attributionId = tokenID
        case .failure(let err):
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), reply: reply)
            return
        }

        // Step 2: Handle host-scoped operations (opKind 12..17) with targetAllowed = 1
        // while keeping explicit allowlist target mandatory for target-scoped ops (2..11).
        let isHostScoped = JanusOperation.hostScopedOperations.contains(request.operation)
        if isHostScoped,
           request.operation == JanusOperation.elevationGrant
            || request.operation == JanusOperation.elevationStatus
            || request.operation == JanusOperation.elevationRevoke {
            handleElevationRequest(
                request,
                opKind: opKind,
                reqValid: reqValid,
                peer: peer,
                policyVersion: activeAllowlist.policyVersion,
                attributionId: attributionId,
                startNs: startNs,
                reply: reply
            )
            return
        }

        // Step 2b: Resolve capability provider & target (synthetic host target for 12..14; allowlist for 2..11)
        guard let provider = registry.provider(for: request.operation) else {
            let err = JanusError(code: .policyDenied, detailCode: "capability_not_registered")
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
            return
        }

        let target: AllowlistTarget
        if isHostScoped {
            target = Self.syntheticHostTarget
        } else {
            guard let targetID = request.params?["target"],
                  !targetID.isEmpty,
                  let matchedTarget = activeAllowlist.target(id: targetID),
                  activeAllowlist.isOperationAllowed(request.operation, targetID: targetID) else {
                let err = JanusError(code: .policyDenied, detailCode: "target_not_allowed")
                finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: activeAllowlist.policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: err
                ), attributionId: attributionId, reply: reply)
                return
            }
            target = matchedTarget
        }

        // Step 3: Real session & promptless TCC preflight passed straight into proved PolicyEngine (zero bypass).
        let session = sessionProvider.currentSessionState()
        let preflight = provider.preflight(for: target)
        let fullPolicy = PolicyEngine.evaluate(
            peerOK: peer.requirementMatched ? 1 : 0,
            reqValid: reqValid,
            opKind: opKind,
            targetAllowed: 1,
            sessionState: session.rawValue,
            tccState: preflight.state.rawValue
        )
        guard fullPolicy.allowed else {
            let err = JanusError(
                code: fullPolicy.janusErrorCode ?? .policyDenied,
                service: preflight.service ?? provider.descriptor.requiredService,
                detailCode: preflight.detailCode ?? "preflight_denied"
            )
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
            return
        }

        // Step 3b: Enforce formally proved step_up_gate for tcc.reset (opKind 14).
        var usedLeaseId: String?
        var forwardedRequest = request
        let maxDeadlineMs = min(request.deadlineMs, provider.descriptor.maxDeadlineMs)
        var effectiveDeadlineMs = maxDeadlineMs
        if request.operation == JanusOperation.tccReset {
            switch evaluateStepUpForRequest(request, scope: JanusOperation.tccReset) {
            case .success(let leaseId):
                usedLeaseId = leaseId
                forwardedRequest = stripSensitiveAuthParams(from: request)
            case .failure(let stepUpErr):
                finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: activeAllowlist.policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: stepUpErr
                ), attributionId: attributionId, reply: reply)
                return
            }
            let remainingMs = maxDeadlineMs - elapsedMs(since: startNs)
            if remainingMs <= 0 {
                finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: activeAllowlist.policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: JanusError(
                        code: .deadlineExceeded,
                        service: provider.descriptor.requiredService,
                        detailCode: "worker_deadline_exceeded"
                    )
                ), attributionId: attributionId, reply: reply)
                return
            }
            effectiveDeadlineMs = remainingMs
        }

        // Step 4: Per-(targetID, op) Admission & CircuitBreaker check
        let breaker = circuitBreakers.breaker(for: target.id, operation: request.operation)
        let inFlight: UInt64 = workerPool.isInFlight(targetID: target.id, operation: request.operation) ? 1 : 0
        let admission = breaker.canAdmit(opKind: opKind, inFlight: inFlight)
        guard admission.allowed else {
            let err = JanusError(
                code: admission.janusErrorCode ?? .targetDegraded,
                service: provider.descriptor.requiredService,
                detailCode: admission.janusErrorCode == .targetBusy ? "target_busy" : "breaker_open"
            )
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
            return
        }

        // Step 5: Submit onto (targetID, op)'s dedicated non-cooperative serial DispatchQueue
        let deadlineMs = effectiveDeadlineMs
        let capturedUsedLeaseId = usedLeaseId
        let capturedForwardedRequest = forwardedRequest
        let submitted = workerPool.submit(
            targetID: target.id,
            operationName: request.operation,
            deadlineMs: deadlineMs,
            operation: { deadline in
                try provider.execute(request: capturedForwardedRequest, target: target, deadline: deadline)
            },
            completion: { [weak self] outcome in
                guard let self else {
                    if case .success(let res) = outcome, let fd = res.attachedFD, fd >= 0 {
                        close(fd)
                    }
                    return
                }
                switch outcome {
                case .success(let result):
                    breaker.recordSuccess()
                    let finalPayload: JanusPayload
                    if case .tccReset(let resetRes) = result.payload, let leaseId = capturedUsedLeaseId {
                        finalPayload = .tccReset(TCCResetResult(
                            service: resetRes.service,
                            bundleId: resetRes.bundleId,
                            reset: resetRes.reset,
                            method: resetRes.method,
                            exitCode: resetRes.exitCode,
                            settingsPaneURL: resetRes.settingsPaneURL,
                            usedLeaseId: leaseId
                        ))
                    } else {
                        finalPayload = result.payload
                    }
                    self.finish(
                        request: request,
                        peer: peer,
                        policyVersion: activeAllowlist.policyVersion,
                        startNs: startNs,
                        response: .success(
                            requestId: request.requestId,
                            operation: request.operation,
                            policyVersion: activeAllowlist.policyVersion,
                            durationMs: self.elapsedMs(since: startNs),
                            payload: finalPayload
                        ),
                        attachFD: result.attachedFD,
                        attributionId: attributionId,
                        reply: reply
                    )
                case .failure(let capError):
                    if capError.isHangFailure {
                        breaker.recordHangFailure()
                    }
                    self.finish(
                        request: request,
                        peer: peer,
                        policyVersion: activeAllowlist.policyVersion,
                        startNs: startNs,
                        response: .failure(
                            requestId: request.requestId,
                            operation: request.operation,
                            policyVersion: activeAllowlist.policyVersion,
                            durationMs: self.elapsedMs(since: startNs),
                            error: capError.error
                        ),
                        attributionId: attributionId,
                        reply: reply
                    )
                case .deadlineExceeded:
                    breaker.recordHangFailure()
                    self.finish(
                        request: request,
                        peer: peer,
                        policyVersion: activeAllowlist.policyVersion,
                        startNs: startNs,
                        response: .failure(
                            requestId: request.requestId,
                            operation: request.operation,
                            policyVersion: activeAllowlist.policyVersion,
                            durationMs: self.elapsedMs(since: startNs),
                            error: JanusError(
                                code: .deadlineExceeded,
                                service: provider.descriptor.requiredService,
                                detailCode: "worker_deadline_exceeded"
                            )
                        ),
                        attributionId: attributionId,
                        reply: reply
                    )
                }
            }
        )

        if !submitted {
            let err = JanusError(code: .targetBusy, detailCode: "target_slot_occupied")
            finish(request: request, peer: peer, policyVersion: activeAllowlist.policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: activeAllowlist.policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
        }
    }

    private func handleElevationRequest(
        _ request: JanusRequest,
        opKind: UInt64,
        reqValid: UInt64,
        peer: PeerIdentity,
        policyVersion: String,
        attributionId: String?,
        startNs: UInt64,
        reply: @escaping @Sendable (ServerReply) -> Void
    ) {
        let session = sessionProvider.currentSessionState()
        let fullPolicy = PolicyEngine.evaluate(
            peerOK: peer.requirementMatched ? 1 : 0,
            reqValid: reqValid,
            opKind: opKind,
            targetAllowed: 1,
            sessionState: session.rawValue,
            tccState: TCCState.granted.rawValue
        )
        guard fullPolicy.allowed else {
            let err = JanusError(code: fullPolicy.janusErrorCode ?? .policyDenied, detailCode: "elevation_policy_denied")
            finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: err
            ), attributionId: attributionId, reply: reply)
            return
        }

        switch request.operation {
        case JanusOperation.elevationStatus:
            finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .success(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: policyVersion,
                durationMs: elapsedMs(since: startNs),
                payload: .elevationStatus(elevationStatusSnapshot())
            ), attributionId: attributionId, reply: reply)

        case JanusOperation.elevationRevoke:
            let leaseIdParam = request.params?["leaseId"]
            let leaseParam = request.params?["lease"]
            if leaseIdParam != nil || leaseParam != nil {
                if let id = leaseIdParam, id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                    ), attributionId: attributionId, reply: reply)
                    return
                }
                if let id = leaseParam, id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                    ), attributionId: attributionId, reply: reply)
                    return
                }
                let requestedID = leaseIdParam ?? leaseParam ?? ""
                guard AllowlistLoader.isSafeToken(requestedID, maxLength: 64) else {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .invalidRequest, detailCode: "invalid_lease_id")
                    ), attributionId: attributionId, reply: reply)
                    return
                }
                let removed = leaseStore.revoke(leaseId: requestedID)
                if removed {
                    notifyElevationStateChanged()
                }
                finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .success(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    payload: .elevationRevoke(ElevationRevokeResult(
                        revokedCount: removed ? 1 : 0,
                        leaseId: requestedID,
                        activeLeaseCount: leaseStore.activeCount()
                    ))
                ), attributionId: attributionId, reply: reply)
            } else {
                let count = leaseStore.revokeAll()
                if count > 0 {
                    notifyElevationStateChanged()
                }
                finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .success(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    payload: .elevationRevoke(ElevationRevokeResult(
                        revokedCount: count,
                        leaseId: nil,
                        activeLeaseCount: leaseStore.activeCount()
                    ))
                ), attributionId: attributionId, reply: reply)
            }

        case JanusOperation.elevationGrant:
            let effectiveDeadlineMs = min(request.deadlineMs, JanusProtocolConstants.maxDeadlineMs)
            let (deadlineNs, deadlineOverflow) = startNs.addingReportingOverflow(UInt64(max(0, effectiveDeadlineMs)) * 1_000_000)
            let effectiveDeadlineNs = deadlineOverflow ? UInt64.max : deadlineNs

            let scope = request.params?["scope"] ?? JanusOperation.tccReset
            guard ElevationLeaseStore.allowedScopes.contains(scope) else {
                finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: JanusError(code: .invalidRequest, detailCode: "invalid_elevation_scope")
                ), attributionId: attributionId, reply: reply)
                return
            }

            let durationSeconds: Int
            if let rawDuration = request.params?["durationSeconds"], !rawDuration.isEmpty {
                guard let parsed = Int(rawDuration),
                      parsed >= ElevationLeaseStore.minDurationSeconds,
                      parsed <= ElevationLeaseStore.maxDurationSeconds else {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .invalidRequest, detailCode: "invalid_elevation_duration")
                    ), attributionId: attributionId, reply: reply)
                    return
                }
                durationSeconds = parsed
            } else {
                durationSeconds = ElevationLeaseStore.defaultDurationSeconds
            }

            if DispatchTime.now().uptimeNanoseconds >= effectiveDeadlineNs {
                finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: JanusError(code: .deadlineExceeded, detailCode: "elevation_deadline_exceeded")
                ), attributionId: attributionId, reply: reply)
                return
            }

            switch evaluateTOTPOnly(for: request) {
            case .success:
                if DispatchTime.now().uptimeNanoseconds >= effectiveDeadlineNs {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .deadlineExceeded, detailCode: "elevation_deadline_exceeded")
                    ), attributionId: attributionId, reply: reply)
                    return
                }
                do {
                    let lease = try leaseStore.grant(scope: scope, durationSeconds: durationSeconds)
                    notifyElevationStateChanged()
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .success(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        payload: .elevationGrant(ElevationGrantResult(granted: true, lease: lease))
                    ), attributionId: attributionId, reply: reply)
                } catch {
                    finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                        requestId: request.requestId,
                        operation: request.operation,
                        policyVersion: policyVersion,
                        durationMs: elapsedMs(since: startNs),
                        error: JanusError(code: .invalidRequest, detailCode: "elevation_grant_failed")
                    ), attributionId: attributionId, reply: reply)
                }
            case .failure(let err):
                finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                    requestId: request.requestId,
                    operation: request.operation,
                    policyVersion: policyVersion,
                    durationMs: elapsedMs(since: startNs),
                    error: err
                ), attributionId: attributionId, reply: reply)
            }

        default:
            finish(request: request, peer: peer, policyVersion: policyVersion, startNs: startNs, response: .failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: JanusError(code: .policyDenied, detailCode: "unknown_elevation_op")
            ), attributionId: attributionId, reply: reply)
        }
    }

    private func evaluateTOTPOnly(for request: JanusRequest) -> Result<Void, JanusError> {
        let enrolled = isTOTPEnrolled()
        var lockedOut = totpVerifier.isLockedOut()
        var totpValid = false
        var detailCode = "totp_code_required"

        if !enrolled {
            let decision = StepUpGate.evaluate(
                requiresStepUp: 1,
                totpEnrolled: 0,
                lockedOut: 0,
                leaseValid: 0,
                totpValid: 0
            )
            return .failure(JanusError(code: decision.janusErrorCode ?? .permissionRequired, detailCode: "totp_not_enrolled"))
        }
        if lockedOut {
            let decision = StepUpGate.evaluate(
                requiresStepUp: 1,
                totpEnrolled: 1,
                lockedOut: 1,
                leaseValid: 0,
                totpValid: 0
            )
            return .failure(JanusError(code: decision.janusErrorCode ?? .targetDegraded, detailCode: "totp_locked_out"))
        }

        guard let rawCode = request.params?["totp"] ?? request.params?["code"], !rawCode.isEmpty else {
            let decision = StepUpGate.evaluate(
                requiresStepUp: 1,
                totpEnrolled: 1,
                lockedOut: 0,
                leaseValid: 0,
                totpValid: 0
            )
            return .failure(JanusError(code: decision.janusErrorCode ?? .policyDenied, detailCode: "totp_code_required"))
        }

        guard let secret = (try? totpStore?.loadSeed()) ?? nil else {
            return .failure(JanusError(code: .permissionRequired, detailCode: "totp_seed_unavailable"))
        }

        switch totpVerifier.verify(code: rawCode, secret: secret) {
        case .valid:
            totpValid = true
            detailCode = "ok"
        case .replayed:
            detailCode = "totp_replayed"
        case .invalidCode:
            detailCode = "totp_invalid"
        case .lockedOut:
            lockedOut = true
            detailCode = "totp_locked_out"
        }

        let decision = StepUpGate.evaluate(
            requiresStepUp: 1,
            totpEnrolled: enrolled ? 1 : 0,
            lockedOut: lockedOut ? 1 : 0,
            leaseValid: 0,
            totpValid: totpValid ? 1 : 0
        )
        guard decision.allowed else {
            return .failure(JanusError(code: decision.janusErrorCode ?? .policyDenied, detailCode: detailCode))
        }
        return .success(())
    }

    private func evaluateStepUpForRequest(_ request: JanusRequest, scope: String) -> Result<String?, JanusError> {
        let enrolled = isTOTPEnrolled()
        var lockedOut = totpVerifier.isLockedOut()
        var leaseValid = false
        var usedLeaseId: String?
        var totpValid = false
        var detailCode = "step_up_required"

        if !enrolled {
            let decision = StepUpGate.evaluate(requiresStepUp: 1, totpEnrolled: 0, lockedOut: 0, leaseValid: 0, totpValid: 0)
            return .failure(JanusError(code: decision.janusErrorCode ?? .permissionRequired, detailCode: "totp_not_enrolled"))
        }
        if lockedOut {
            let decision = StepUpGate.evaluate(requiresStepUp: 1, totpEnrolled: 1, lockedOut: 1, leaseValid: 0, totpValid: 0)
            return .failure(JanusError(code: decision.janusErrorCode ?? .targetDegraded, detailCode: "totp_locked_out"))
        }

        let requestedLeaseID = request.params?["leaseId"] ?? request.params?["lease"]
        if let requestedLeaseID, !requestedLeaseID.isEmpty {
            if AllowlistLoader.isSafeToken(requestedLeaseID, maxLength: 64),
               let matched = leaseStore.activeLease(id: requestedLeaseID, for: scope) {
                leaseValid = true
                usedLeaseId = matched.leaseId
            } else {
                detailCode = "lease_invalid_or_expired"
            }
        } else if let matched = leaseStore.activeLease(id: nil, for: scope) {
            leaseValid = true
            usedLeaseId = matched.leaseId
        }

        if !leaseValid, let rawCode = request.params?["totp"] ?? request.params?["code"], !rawCode.isEmpty {
            guard let secret = (try? totpStore?.loadSeed()) ?? nil else {
                return .failure(JanusError(code: .permissionRequired, detailCode: "totp_seed_unavailable"))
            }
            switch totpVerifier.verify(code: rawCode, secret: secret) {
            case .valid:
                totpValid = true
                detailCode = "ok"
            case .replayed:
                detailCode = "totp_replayed"
            case .invalidCode:
                detailCode = "totp_invalid"
            case .lockedOut:
                lockedOut = true
                detailCode = "totp_locked_out"
            }
        }

        let decision = StepUpGate.evaluate(
            requiresStepUp: 1,
            totpEnrolled: enrolled ? 1 : 0,
            lockedOut: lockedOut ? 1 : 0,
            leaseValid: leaseValid ? 1 : 0,
            totpValid: totpValid ? 1 : 0
        )
        guard decision.allowed else {
            return .failure(JanusError(code: decision.janusErrorCode ?? .policyDenied, detailCode: detailCode))
        }
        return .success(usedLeaseId)
    }

    private func stripSensitiveAuthParams(from request: JanusRequest) -> JanusRequest {
        guard var params = request.params else { return request }
        params.removeValue(forKey: "totp")
        params.removeValue(forKey: "code")
        params.removeValue(forKey: "leaseId")
        params.removeValue(forKey: "lease")
        return JanusRequest(
            version: request.version,
            requestId: request.requestId,
            operation: request.operation,
            deadlineMs: request.deadlineMs,
            params: params.isEmpty ? nil : params,
            attributionToken: request.attributionToken
        )
    }

    private func isRequestSchemaValid(_ request: JanusRequest) -> Bool {
        guard request.version == JanusProtocolConstants.wireVersion else { return false }
        guard !request.requestId.isEmpty, request.requestId.utf8.count <= 128 else { return false }
        guard !request.operation.isEmpty, request.operation.utf8.count <= 64 else { return false }
        guard request.deadlineMs >= 1 && request.deadlineMs <= JanusProtocolConstants.maxDeadlineMs else { return false }
        return true
    }

    private func elapsedMs(since startNs: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= startNs else { return 0 }
        return Int((now - startNs) / 1_000_000)
    }

    private func verifyAttributionToken(for request: JanusRequest, allowlist: AllowlistConfig) -> Result<String?, JanusError> {
        guard let rawToken = request.attributionToken, !rawToken.isEmpty else {
            return .success(nil)
        }
        guard let entry = AttributionTokenStore.verify(
            rawToken: rawToken,
            operation: request.operation,
            entries: allowlist.attributionTokens
        ) else {
            return .failure(JanusError(code: .policyDenied, detailCode: "invalid_attribution_token"))
        }
        return .success(entry.tokenId)
    }

    private func finish(
        request: JanusRequest,
        peer: PeerIdentity,
        policyVersion: String,
        startNs: UInt64,
        response: JanusResponse,
        attachFD: Int32? = nil,
        attributionId: String? = nil,
        reply: @escaping @Sendable (ServerReply) -> Void
    ) {
        let record = AuditRecord(
            requestId: request.requestId,
            peerBundle: peer.auditPrincipal,
            peerUID: UInt32(peer.uid),
            operation: request.operation,
            durationMs: elapsedMs(since: startNs),
            resultCode: response.ok ? "OK" : (response.error?.code.rawValue ?? JanusErrorCode.internalError.rawValue),
            policyVersion: policyVersion,
            attributionId: attributionId
        )
        do {
            try auditLog.append(record)
            reply(ServerReply(response: response, attachFD: attachFD))
        } catch {
            if let attachFD, attachFD >= 0 {
                close(attachFD)
            }
            let failResponse = JanusResponse.failure(
                requestId: request.requestId,
                operation: request.operation,
                policyVersion: policyVersion,
                durationMs: elapsedMs(since: startNs),
                error: JanusError(code: .internalError, detailCode: "audit_write_failed")
            )
            reply(ServerReply(response: failResponse, attachFD: nil))
        }
    }
}

private final class RuntimeBox: @unchecked Sendable {
    weak var runtime: JanusHostRuntime?
}
