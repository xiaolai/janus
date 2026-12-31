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
        workerPool: PerPIDWorkerPool = PerPIDWorkerPool()
    ) {
        self.hostVersion = hostVersion
        self.socketPath = socketPath
        self._allowlist = allowlist
        self.auditLog = auditLog
        self.registry = registry
        self.sessionProvider = sessionProvider
        self.circuitBreakers = circuitBreakers
        self.workerPool = workerPool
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
            targetIds: targetIds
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
            payload = .capabilities(registry.descriptors())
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

        // Step 2: Resolve capability provider & allowlisted target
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

        guard let targetID = request.params?["target"],
              !targetID.isEmpty,
              let target = activeAllowlist.target(id: targetID),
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
        let deadlineMs = min(request.deadlineMs, provider.descriptor.maxDeadlineMs)
        let submitted = workerPool.submit(
            targetID: target.id,
            operationName: request.operation,
            deadlineMs: deadlineMs,
            operation: { deadline in
                try provider.execute(request: request, target: target, deadline: deadline)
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
                            payload: result.payload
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
