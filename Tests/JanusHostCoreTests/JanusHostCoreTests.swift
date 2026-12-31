import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport
import XCTest

private struct AllowPeerAuth: PeerAuthenticator {
    func authenticate(socketFD: Int32) throws -> PeerIdentity {
        PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.test-peer",
            teamIdentifier: nil,
            requirementMatched: true
        )
    }
}

private final class StubTitleProvider: CapabilityProvider, @unchecked Sendable {
    let descriptor = CapabilityDescriptor(
        name: JanusOperation.testWindowTitle,
        requiredService: "Accessibility",
        readOnly: true,
        maxDeadlineMs: 5000
    )

    var tccState: TCCState = .granted
    var gate: DispatchSemaphore?
    var titleToReturn: String = "SECRET_TITLE_CANARY_42"
    var attachFDOnReturn: Bool = false

    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: tccState, service: "Accessibility")
    }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        if let gate {
            _ = gate.wait(timeout: .now() + .seconds(5))
        }
        let fd: Int32? = attachFDOnReturn
            ? (try? SocketFDTransfer.createAnonymousFD(with: Data("late".utf8)))
            : nil
        return CapabilityExecutionResult(
            payload: .windowTitle(WindowTitleResult(
                targetId: target.id,
                pid: 1234,
                launchGeneration: "1234-99",
                title: titleToReturn,
                hasActiveSheet: false
            )),
            attachedFD: fd
        )
    }
}

final class JanusHostCoreTests: XCTestCase {
    func testFullPipelineAndAuditCanaryRedaction() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("h.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let provider = StubTitleProvider()
        let allowlist = AllowlistConfig(
            policyVersion: "v1-core",
            targets: [AllowlistTarget(
                id: "fixture-app",
                bundleIdentifier: "com.example.JanusTestTarget",
                allowedOperations: [JanusOperation.testWindowTitle]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let resp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "req-ok-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "fixture-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertTrue(resp.response.ok)
        if case .windowTitle(let titleRes) = resp.response.payload {
            XCTAssertEqual(titleRes.title, "SECRET_TITLE_CANARY_42")
        } else {
            XCTFail("Expected windowTitle payload")
        }

        // Disallowed target refused
        let denied = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "req-deny-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "unauthorized-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(denied.response.ok)
        XCTAssertEqual(denied.response.error?.code, .policyDenied)

        // Audit log must NEVER contain window title canary
        let auditContents = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertFalse(auditContents.contains("SECRET_TITLE_CANARY_42"))
        XCTAssertTrue(auditContents.contains("req-ok-1"))
        XCTAssertTrue(auditContents.contains("POLICY_DENIED"))
    }

    /// 100-call simulated hung-target flood:
    /// - 3 hangs trip CB -> Open (`DEADLINE_EXCEEDED`)
    /// - remaining 97 calls fail fast (`TARGET_DEGRADED`)
    /// - concurrent `health` probes stay `p95 < 50ms` even while a worker is actively blocked
    /// - late result (with attached FD) is cleanly discarded without leaking
    func testHundredCallHungTargetFloodAndControlPlaneLatency() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("f.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        let gate = DispatchSemaphore(value: 0)
        let provider = StubTitleProvider()
        provider.gate = gate
        provider.attachFDOnReturn = true

        let allowlist = AllowlistConfig(
            policyVersion: "v1-flood",
            targets: [AllowlistTarget(
                id: "hung-target",
                bundleIdentifier: "com.example.Hung",
                allowedOperations: [JanusOperation.testWindowTitle]
            )]
        )

        let lateDiscardSem = DispatchSemaphore(value: 0)
        let workerPool = PerPIDWorkerPool(onLateDiscard: { _ in
            lateDiscardSem.signal()
        })
        let breakerRegistry = CircuitBreakerRegistry(
            threshold: 3,
            backoffSchedule: [60.0]
        )

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua),
            circuitBreakers: breakerRegistry,
            workerPool: workerPool
        )
        try runtime.start()
        defer { runtime.stop() }

        // 1. Trigger 3 hangs (sequentially releasing the gate between hangs so the slot frees after each late discard).
        var deadlineCount = 0
        for i in 0..<3 {
            let res = try UnixSocketClient.send(
                request: JanusRequest(
                    requestId: "hang-\(i)",
                    operation: JanusOperation.testWindowTitle,
                    deadlineMs: 60,
                    params: ["target": "hung-target"]
                ),
                socketPath: socketPath,
                timeoutMs: 1000
            )
            XCTAssertFalse(res.response.ok)
            XCTAssertEqual(res.response.error?.code, .deadlineExceeded)
            deadlineCount += 1

            // While the worker is actively blocked, concurrent target call gets TARGET_BUSY
            // while control-lane health still responds immediately.
            if i == 0 {
                let busy = try UnixSocketClient.send(
                    request: JanusRequest(
                        requestId: "busy-check",
                        operation: JanusOperation.testWindowTitle,
                        deadlineMs: 200,
                        params: ["target": "hung-target"]
                    ),
                    socketPath: socketPath,
                    timeoutMs: 500
                )
                XCTAssertFalse(busy.response.ok)
                XCTAssertEqual(busy.response.error?.code, .targetBusy)

                let tHealth = DispatchTime.now().uptimeNanoseconds
                let liveHealth = try UnixSocketClient.send(
                    request: JanusRequest(requestId: "health-during-hang", operation: JanusOperation.health),
                    socketPath: socketPath,
                    timeoutMs: 200
                )
                let liveHealthMs = Double(DispatchTime.now().uptimeNanoseconds - tHealth) / 1_000_000.0
                XCTAssertTrue(liveHealth.response.ok)
                XCTAssertLessThan(liveHealthMs, 50.0)
            }

            // Release hung worker, wait for late-result discard & slot release before next hang.
            gate.signal()
            XCTAssertEqual(lateDiscardSem.wait(timeout: .now() + .seconds(2)), .success)
            let waitDeadline = Date().addingTimeInterval(1.0)
            while workerPool.isInFlight(targetID: "hung-target", operation: JanusOperation.testWindowTitle) && Date() < waitDeadline {
                usleep(2_000)
            }
            XCTAssertFalse(workerPool.isInFlight(targetID: "hung-target", operation: JanusOperation.testWindowTitle))
        }
        XCTAssertEqual(deadlineCount, 3)
        XCTAssertEqual(workerPool.lateDiscardCount(), 3)
        XCTAssertEqual(breakerRegistry.openBreakers(), ["hung-target::test_window.title"])

        // 2. Send remaining 97 calls against the open breaker — every one returns TARGET_DEGRADED fast!
        var degradedCount = 0
        for i in 3..<100 {
            let res = try UnixSocketClient.send(
                request: JanusRequest(
                    requestId: "flood-\(i)",
                    operation: JanusOperation.testWindowTitle,
                    deadlineMs: 500,
                    params: ["target": "hung-target"]
                ),
                socketPath: socketPath,
                timeoutMs: 1000
            )
            XCTAssertFalse(res.response.ok)
            XCTAssertEqual(res.response.error?.code, .targetDegraded)
            degradedCount += 1
        }
        XCTAssertEqual(degradedCount, 97)

        // 3. Measure 25 control-lane `health` calls while breaker is Open — p95 must stay < 50ms.
        var latenciesMs: [Double] = []
        for i in 0..<25 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let healthResp = try UnixSocketClient.send(
                request: JanusRequest(requestId: "health-\(i)", operation: JanusOperation.health),
                socketPath: socketPath,
                timeoutMs: 500
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            XCTAssertTrue(healthResp.response.ok)
            if case .health(let report) = healthResp.response.payload {
                XCTAssertEqual(report.status, "degraded")
                XCTAssertEqual(report.openBreakers, ["hung-target::test_window.title"])
            } else {
                XCTFail("Expected health payload")
            }
            latenciesMs.append(elapsedMs)
        }
        latenciesMs.sort()
        let p95 = latenciesMs[Int(Double(latenciesMs.count - 1) * 0.95)]
        XCTAssertLessThan(p95, 50.0, "Control-lane health p95 latency exceeded 50ms: \(p95)ms")
        XCTAssertEqual(workerPool.activeInFlightCount(), 0)
    }

    func testAuditWriteFailureFailsClosed() throws {
        let dir = try makeShortTempDir()
        let auditDir = try makeShortTempDir()
        defer {
            chmod(auditDir.path, 0o700)
            try? FileManager.default.removeItem(at: auditDir)
            try? FileManager.default.removeItem(at: dir)
        }

        let socketPath = dir.appendingPathComponent("a.sock").path
        let auditPath = auditDir.appendingPathComponent("audit.log").path
        let provider = StubTitleProvider()
        provider.attachFDOnReturn = true
        let allowlist = AllowlistConfig(
            policyVersion: "v1-audit-fail",
            targets: [AllowlistTarget(
                id: "fixture-app",
                bundleIdentifier: "com.example.JanusTestTarget",
                allowedOperations: [JanusOperation.testWindowTitle]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        // Trigger AuditLogError.directoryInsecure deterministically (even under elevated UIDs).
        XCTAssertEqual(chmod(auditDir.path, 0o755), 0)

        let healthResp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "audit-fail-health", operation: JanusOperation.health),
            socketPath: socketPath
        )
        XCTAssertFalse(healthResp.response.ok)
        XCTAssertEqual(healthResp.response.error?.code, .internalError)
        XCTAssertEqual(healthResp.response.error?.detailCode, "audit_write_failed")

        let workerResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "audit-fail-worker",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "fixture-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(workerResp.response.ok)
        XCTAssertEqual(workerResp.response.error?.code, .internalError)
        XCTAssertEqual(workerResp.response.error?.detailCode, "audit_write_failed")
    }

    func testAttributionTokenEnforcementAndRawTokenCanary() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("tok.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        let rawCanaryToken = "RAW_ATTRIBUTION_SECRET_CANARY_XYZZY_4019"
        let tokenEntry = AttributionTokenEntry(
            tokenId: "agent-ci-42",
            sha256: AttributionTokenStore.sha256Hex(of: rawCanaryToken),
            label: "CI Agent",
            allowedOperations: [JanusOperation.testWindowTitle]
        )

        let allowlist = AllowlistConfig(
            policyVersion: "v2-tok",
            targets: [AllowlistTarget(
                id: "fixture-app",
                bundleIdentifier: "com.example.JanusTestTarget",
                allowedOperations: [JanusOperation.testWindowTitle]
            )],
            attributionTokens: [tokenEntry]
        )

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [StubTitleProvider()]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        // 1. Valid token succeeds and writes attributionId into AuditLog
        let okResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "tok-ok-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "fixture-app"],
                attributionToken: rawCanaryToken
            ),
            socketPath: socketPath
        )
        XCTAssertTrue(okResp.response.ok)

        // 2. Wrong token fails closed with POLICY_DENIED / invalid_attribution_token
        let badResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "tok-bad-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "fixture-app"],
                attributionToken: "WRONG_SECRET_CANARY_TOKEN_0000"
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(badResp.response.ok)
        XCTAssertEqual(badResp.response.error?.code, .policyDenied)
        XCTAssertEqual(badResp.response.error?.detailCode, "invalid_attribution_token")

        // 3. Op-scoped token denied on disallowed operation (health)
        let scopedDeny = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "tok-scope-1",
                operation: JanusOperation.health,
                attributionToken: rawCanaryToken
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(scopedDeny.response.ok)
        XCTAssertEqual(scopedDeny.response.error?.code, .policyDenied)
        XCTAssertEqual(scopedDeny.response.error?.detailCode, "invalid_attribution_token")

        // 4. Token presented when allowlist has nil attributionTokens store fails closed
        let emptyStoreSocket = dir.appendingPathComponent("tok2.sock").path
        let emptyStoreAudit = dir.appendingPathComponent("audit2.log").path
        let runtimeNoStore = JanusHostRuntime(
            socketPath: emptyStoreSocket,
            allowlist: AllowlistConfig(
                policyVersion: "v2-no-tok",
                targets: [AllowlistTarget(
                    id: "fixture-app",
                    bundleIdentifier: "com.example.JanusTestTarget",
                    allowedOperations: [JanusOperation.testWindowTitle]
                )]
            ),
            auditLog: try AuditLog(path: emptyStoreAudit),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [StubTitleProvider()]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtimeNoStore.start()
        defer { runtimeNoStore.stop() }

        let noStoreResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "tok-nostore-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "fixture-app"],
                attributionToken: rawCanaryToken
            ),
            socketPath: emptyStoreSocket
        )
        XCTAssertFalse(noStoreResp.response.ok)
        XCTAssertEqual(noStoreResp.response.error?.code, .policyDenied)
        XCTAssertEqual(noStoreResp.response.error?.detailCode, "invalid_attribution_token")

        // 5. Canary proof: raw tokens NEVER appear in AuditLog JSONL, only tokenId appears!
        let auditContents = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertFalse(auditContents.contains(rawCanaryToken))
        XCTAssertFalse(auditContents.contains("WRONG_SECRET_CANARY_TOKEN_0000"))
        XCTAssertTrue(auditContents.contains("\"attributionId\":\"agent-ci-42\""))

        let audit2Contents = try String(contentsOfFile: emptyStoreAudit, encoding: .utf8)
        XCTAssertFalse(audit2Contents.contains(rawCanaryToken))
    }

    func testHeadlessProviderRunsWhenGUIAbsent() throws {
        final class HeadlessStubProvider: CapabilityProvider {
            let descriptor = CapabilityDescriptor(
                name: JanusOperation.workspaceRead,
                requiredService: nil,
                readOnly: true,
                maxDeadlineMs: 5000
            )
            var requiresAquaSession: Bool { false }
            func preflight() -> CapabilityPreflight { .granted }
            func execute(request: JanusRequest, target: AllowlistTarget, deadline: DispatchTime) throws -> CapabilityExecutionResult {
                CapabilityExecutionResult(payload: .workspaceRead(WorkspaceReadResult(
                    targetId: target.id,
                    relativePath: "a.txt",
                    bytes: 2,
                    sha256: String(repeating: "0", count: 64),
                    contentBase64: Data("hi".utf8).base64EncodedString()
                )))
            }
        }

        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("h2.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: AllowlistConfig(
                policyVersion: "v2-headless",
                targets: [AllowlistTarget(
                    id: "ws-target",
                    bundleIdentifier: "com.example.Workspace",
                    allowedOperations: [JanusOperation.workspaceRead, JanusOperation.testWindowTitle]
                )]
            ),
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [HeadlessStubProvider(), StubTitleProvider()]),
            sessionProvider: StaticSessionStateProvider(.guiAbsent)
        )
        try runtime.start()
        defer { runtime.stop() }

        let wsResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ws-gui-absent-1",
                operation: JanusOperation.workspaceRead,
                params: ["target": "ws-target", "path": "a.txt"]
            ),
            socketPath: socketPath
        )
        XCTAssertTrue(wsResp.response.ok)

        let titleResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ax-gui-absent-1",
                operation: JanusOperation.testWindowTitle,
                params: ["target": "ws-target"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(titleResp.response.ok)
        XCTAssertEqual(titleResp.response.error?.code, .guiAbsent)
    }

    func testPerOperationBreakerIsolationAndAllowlistReloadAndTargetIds() throws {
        final class HungCaptureStub: CapabilityProvider {
            let descriptor = CapabilityDescriptor(
                name: JanusOperation.capture,
                requiredService: "ScreenCapture",
                readOnly: true,
                maxDeadlineMs: 5000
            )
            func preflight() -> CapabilityPreflight { CapabilityPreflight(state: .granted, service: "ScreenCapture") }
            func execute(request: JanusRequest, target: AllowlistTarget, deadline: DispatchTime) throws -> CapabilityExecutionResult {
                throw CapabilityError(code: .pickerStalled, service: "ScreenCapture", detailCode: "stalled", isHangFailure: true)
            }
        }
        final class FastWorkspaceStub: CapabilityProvider {
            let descriptor = CapabilityDescriptor(
                name: JanusOperation.workspaceRead,
                requiredService: nil,
                readOnly: true,
                maxDeadlineMs: 5000
            )
            var requiresAquaSession: Bool { false }
            func preflight() -> CapabilityPreflight { .granted }
            func execute(request: JanusRequest, target: AllowlistTarget, deadline: DispatchTime) throws -> CapabilityExecutionResult {
                CapabilityExecutionResult(payload: .workspaceRead(WorkspaceReadResult(
                    targetId: target.id,
                    relativePath: "a.txt",
                    bytes: 2,
                    sha256: String(repeating: "0", count: 64),
                    contentBase64: "aGk="
                )))
            }
        }
        final class PerTargetAutoStub: CapabilityProvider {
            let descriptor = CapabilityDescriptor(
                name: JanusOperation.appleEventsQuery,
                requiredService: "Automation",
                readOnly: true,
                maxDeadlineMs: 4000
            )
            func preflight() -> CapabilityPreflight {
                CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "per_target_automation_only")
            }
            func preflight(for target: AllowlistTarget) -> CapabilityPreflight {
                CapabilityPreflight(state: .granted, service: "Automation")
            }
            func execute(request: JanusRequest, target: AllowlistTarget, deadline: DispatchTime) throws -> CapabilityExecutionResult {
                CapabilityExecutionResult(payload: .appleEventsQuery(AppleEventsQueryResult(
                    targetId: target.id,
                    queryId: "running_state",
                    value: "true",
                    cached: false
                )))
            }
        }

        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let socketPath = dir.appendingPathComponent("iso.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let allowlistFile = dir.appendingPathComponent("allow.json")

        let initial = AllowlistConfig(
            policyVersion: "v3-initial",
            targets: [
                AllowlistTarget(
                    id: "zeta",
                    bundleIdentifier: "com.example.Zeta",
                    allowedOperations: [JanusOperation.capture, JanusOperation.workspaceRead, JanusOperation.appleEventsQuery]
                ),
                AllowlistTarget(
                    id: "alpha",
                    bundleIdentifier: "com.example.Alpha",
                    allowedOperations: [JanusOperation.workspaceRead]
                ),
                AllowlistTarget(
                    id: "alpha",
                    bundleIdentifier: "com.example.AlphaDup",
                    allowedOperations: [JanusOperation.workspaceRead]
                ),
            ]
        )
        let breakers = CircuitBreakerRegistry(threshold: 1, backoffSchedule: [60.0])
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: initial,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowPeerAuth(),
            registry: CapabilityRegistry(providers: [HungCaptureStub(), FastWorkspaceStub(), PerTargetAutoStub()]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua),
            circuitBreakers: breakers
        )
        try runtime.start()
        defer { runtime.stop() }

        // Trip capture breaker on zeta.
        let capFail = try UnixSocketClient.send(
            request: JanusRequest(requestId: "cap-hang", operation: JanusOperation.capture, params: ["target": "zeta"]),
            socketPath: socketPath
        )
        XCTAssertFalse(capFail.response.ok)
        XCTAssertEqual(breakers.openBreakers(), ["zeta::capture"])

        // workspace.read on the SAME target stays healthy and NOT degraded!
        let wsOK = try UnixSocketClient.send(
            request: JanusRequest(requestId: "ws-ok", operation: JanusOperation.workspaceRead, params: ["target": "zeta", "path": "a.txt"]),
            socketPath: socketPath
        )
        XCTAssertTrue(wsOK.response.ok)

        // apple_events.query uses per-target preflight(for:) rather than global unknown.
        let aeOK = try UnixSocketClient.send(
            request: JanusRequest(requestId: "ae-ok", operation: JanusOperation.appleEventsQuery, params: ["target": "zeta", "queryId": "running_state"]),
            socketPath: socketPath
        )
        XCTAssertTrue(aeOK.response.ok)

        let health = runtime.buildHealthReport()
        XCTAssertEqual(health.targetIds, ["alpha", "zeta"])
        XCTAssertEqual(health.readiness?.permissions["Automation"], "per_target")
        let capByName = Dictionary(uniqueKeysWithValues: (health.readiness?.capabilities ?? []).map { ($0.name, $0.status) })
        XCTAssertEqual(capByName[JanusOperation.capture], "degraded")
        XCTAssertEqual(capByName[JanusOperation.workspaceRead], "ready")
        XCTAssertEqual(capByName[JanusOperation.appleEventsQuery], "per_target")

        // Live reload succeeds with 0600 valid JSON and preserves prior config on error.
        let updatedJSON = """
        {"version":1,"policyVersion":"v3-reloaded","targets":[{"id":"beta","bundleIdentifier":"com.example.Beta","allowedOperations":["workspace.read"]}]}
        """
        try Data(updatedJSON.utf8).write(to: allowlistFile)
        XCTAssertEqual(chmod(allowlistFile.path, 0o600), 0)
        try runtime.reloadAllowlist(from: allowlistFile.path)
        XCTAssertEqual(runtime.buildHealthReport().policyVersion, "v3-reloaded")
        XCTAssertEqual(runtime.buildHealthReport().targetIds, ["beta"])

        // Bad permissions reload fails closed and preserves v3-reloaded.
        XCTAssertEqual(chmod(allowlistFile.path, 0o644), 0)
        XCTAssertThrowsError(try runtime.reloadAllowlist(from: allowlistFile.path))
        XCTAssertEqual(runtime.buildHealthReport().policyVersion, "v3-reloaded")
        XCTAssertEqual(runtime.buildHealthReport().targetIds, ["beta"])
    }

    private func makeShortTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jh-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(url.path, 0o700)
        return url
    }
}
