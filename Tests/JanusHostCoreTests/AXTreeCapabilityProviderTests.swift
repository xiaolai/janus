import Darwin
import Foundation
@testable import JanusCapabilityAX
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport
import XCTest

private struct AllowTestPeer: PeerAuthenticator {
    func authenticate(socketFD: Int32) throws -> PeerIdentity {
        PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.ax-test-peer",
            teamIdentifier: nil,
            requirementMatched: true
        )
    }
}

private final class RecordedBoundsBox: @unchecked Sendable {
    private let lock = NSLock()
    var lastDepth: Int?
    var lastNodes: Int?

    func record(depth: Int, nodes: Int) {
        lock.withLock {
            lastDepth = depth
            lastNodes = nodes
        }
    }
}

final class AXTreeCapabilityProviderTests: XCTestCase {
    private static func sampleNode(depth: Int = 1) -> AXTreeNode {
        AXTreeNode(
            identifier: "root",
            title: "Fixture Window",
            role: "AXWindow",
            bounds: AXBounds(x: 0, y: 0, width: 320, height: 180),
            isEnabled: true,
            hasKeyboardFocus: true,
            hasActiveSheet: false,
            children: depth > 1 ? [
                AXTreeNode(
                    identifier: "child",
                    title: "Label",
                    role: "AXStaticText",
                    bounds: AXBounds(x: 10, y: 10, width: 100, height: 20),
                    isEnabled: true,
                    hasKeyboardFocus: false
                ),
            ] : []
        )
    }

    private func makeShortTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ax-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(url.path, 0o700)
        return url
    }

    func testDepthAndNodeCapClamping() throws {
        // Default host cap preserves AXHelpers.maxTreeDepth (8) and maxTreeNodes (128).
        let defaultBounds = try AXTreeCapabilityProvider.parseBounds(
            params: nil,
            maxDepthLimit: AXHelpers.maxTreeDepth,
            maxNodesLimit: AXHelpers.maxTreeNodes
        )
        XCTAssertEqual(defaultBounds.maxDepth, 8)
        XCTAssertEqual(defaultBounds.maxNodes, 128)

        let lowBounds = try AXTreeCapabilityProvider.parseBounds(
            params: ["maxDepth": "0", "maxNodes": "-4"],
            maxDepthLimit: 16,
            maxNodesLimit: 128
        )
        XCTAssertEqual(lowBounds.maxDepth, 1)
        XCTAssertEqual(lowBounds.maxNodes, 1)

        let sixteenBounds = try AXTreeCapabilityProvider.parseBounds(
            params: ["maxDepth": "16", "maxNodes": "999"],
            maxDepthLimit: 16,
            maxNodesLimit: 128
        )
        XCTAssertEqual(sixteenBounds.maxDepth, 16)
        XCTAssertEqual(sixteenBounds.maxNodes, 128)

        let clampedBounds = try AXTreeCapabilityProvider.parseBounds(
            params: ["maxDepth": "25", "maxNodes": "64"],
            maxDepthLimit: 16,
            maxNodesLimit: 128
        )
        XCTAssertEqual(clampedBounds.maxDepth, 16)
        XCTAssertEqual(clampedBounds.maxNodes, 64)

        // End-to-end provider execute forwards clamped depth/nodes to injected fetcher.
        let box = RecordedBoundsBox()
        let provider = AXTreeCapabilityProvider(
            trustProbe: { true },
            maxDepthLimit: 16,
            maxNodesLimit: 128,
            nodeFetcher: { _, _, maxDepth, maxNodes, _ in
                box.record(depth: maxDepth, nodes: maxNodes)
                return Self.sampleNode(depth: maxDepth)
            }
        )
        let target = AllowlistTarget(
            id: "fixture-app",
            bundleIdentifier: "com.example.fixture",
            allowedOperations: [JanusOperation.axTree]
        )
        let req = JanusRequest(
            requestId: "ax-clamp-1",
            operation: JanusOperation.axTree,
            params: ["target": "fixture-app", "maxDepth": "99", "maxNodes": "500"]
        )
        let result = try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))
        XCTAssertEqual(box.lastDepth, 16)
        XCTAssertEqual(box.lastNodes, 128)
        if case .axTree(let root) = result.payload {
            XCTAssertEqual(root.role, "AXWindow")
        } else {
            XCTFail("Expected axTree payload")
        }
    }

    func testInvalidParameterRejectionReturnsInvalidRequest() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("a.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let provider = AXTreeCapabilityProvider(
            trustProbe: { true },
            maxDepthLimit: 16,
            maxNodesLimit: 128,
            nodeFetcher: { _, _, _, _, _ in Self.sampleNode() }
        )
        let allowlist = AllowlistConfig(
            policyVersion: "v1-ax-invalid",
            targets: [AllowlistTarget(
                id: "fixture-app",
                bundleIdentifier: "com.example.fixture",
                allowedOperations: [JanusOperation.axTree]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowTestPeer(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let badCases: [[String: String]] = [
            ["target": "fixture-app", "maxDepth": "abc"],
            ["target": "fixture-app", "maxDepth": "1.5"],
            ["target": "fixture-app", "maxDepth": "true"],
            ["target": "fixture-app", "maxDepth": ""],
            ["target": "fixture-app", "maxDepth": " 4 "],
            ["target": "fixture-app", "maxNodes": "nan"],
            ["target": "fixture-app", "maxNodes": "2.0"],
            ["target": "fixture-app", "maxNodes": "false"],
            ["target": "fixture-app", "maxNodes": ""],
        ]
        for (idx, params) in badCases.enumerated() {
            let resp = try UnixSocketClient.send(
                request: JanusRequest(
                    requestId: "ax-bad-\(idx)",
                    operation: JanusOperation.axTree,
                    params: params
                ),
                socketPath: socketPath
            )
            XCTAssertFalse(resp.response.ok, "Expected failure for params \(params)")
            XCTAssertEqual(resp.response.error?.code, .invalidRequest, "Expected INVALID_REQUEST for \(params)")
            XCTAssertEqual(resp.response.error?.service, "Accessibility")
        }
    }

    func testAllowlistPolicyGatingDeniesDisallowedOperationAndTarget() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("p.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let provider = AXTreeCapabilityProvider(
            trustProbe: { true },
            nodeFetcher: { _, _, _, _, _ in Self.sampleNode() }
        )
        let allowlist = AllowlistConfig(
            policyVersion: "v1-ax-policy",
            targets: [AllowlistTarget(
                id: "title-only-app",
                bundleIdentifier: "com.example.title-only",
                allowedOperations: [JanusOperation.testWindowTitle]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowTestPeer(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let deniedOp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ax-deny-op",
                operation: JanusOperation.axTree,
                params: ["target": "title-only-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(deniedOp.response.ok)
        XCTAssertEqual(deniedOp.response.error?.code, .policyDenied)

        let deniedTarget = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ax-deny-target",
                operation: JanusOperation.axTree,
                params: ["target": "unknown-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(deniedTarget.response.ok)
        XCTAssertEqual(deniedTarget.response.error?.code, .policyDenied)
    }

    func testUngrantedTCCReturnsPermissionRequired() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("t.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let provider = AXTreeCapabilityProvider(
            trustProbe: { false },
            nodeFetcher: { _, _, _, _, _ in Self.sampleNode() }
        )
        XCTAssertEqual(provider.preflight().state, .required)
        XCTAssertEqual(provider.preflight().service, "Accessibility")
        XCTAssertEqual(provider.preflight().detailCode, "ax_not_trusted")

        let allowlist = AllowlistConfig(
            policyVersion: "v1-ax-tcc",
            targets: [AllowlistTarget(
                id: "fixture-app",
                bundleIdentifier: "com.example.fixture",
                allowedOperations: [JanusOperation.axTree]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowTestPeer(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let resp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ax-tcc-denied",
                operation: JanusOperation.axTree,
                params: ["target": "fixture-app"]
            ),
            socketPath: socketPath
        )
        XCTAssertFalse(resp.response.ok)
        XCTAssertEqual(resp.response.error?.code, .permissionRequired)
        XCTAssertEqual(resp.response.error?.service, "Accessibility")
        XCTAssertEqual(resp.response.error?.detailCode, "ax_not_trusted")
    }

    func testHungTargetTimeoutTripsCircuitBreakerToDegraded() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("h.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let gate = DispatchSemaphore(value: 0)
        let lateDiscardSem = DispatchSemaphore(value: 0)
        let workerPool = PerPIDWorkerPool(onLateDiscard: { _ in
            lateDiscardSem.signal()
        })
        let breakerRegistry = CircuitBreakerRegistry(threshold: 3, backoffSchedule: [60.0])

        let provider = AXTreeCapabilityProvider(
            trustProbe: { true },
            nodeFetcher: { _, _, _, _, _ in
                _ = gate.wait(timeout: .now() + .seconds(5))
                return Self.sampleNode()
            }
        )
        let allowlist = AllowlistConfig(
            policyVersion: "v1-ax-hang",
            targets: [AllowlistTarget(
                id: "hung-ax",
                bundleIdentifier: "com.example.hung-ax",
                allowedOperations: [JanusOperation.axTree]
            )]
        )
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: allowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: AllowTestPeer(),
            registry: CapabilityRegistry(providers: [provider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua),
            circuitBreakers: breakerRegistry,
            workerPool: workerPool
        )
        try runtime.start()
        defer { runtime.stop() }

        for i in 0..<3 {
            let resp = try UnixSocketClient.send(
                request: JanusRequest(
                    requestId: "ax-hang-\(i)",
                    operation: JanusOperation.axTree,
                    deadlineMs: 60,
                    params: ["target": "hung-ax"]
                ),
                socketPath: socketPath,
                timeoutMs: 1000
            )
            XCTAssertFalse(resp.response.ok)
            XCTAssertEqual(resp.response.error?.code, .deadlineExceeded)

            gate.signal()
            XCTAssertEqual(lateDiscardSem.wait(timeout: .now() + .seconds(2)), .success)
            let waitDeadline = Date().addingTimeInterval(1.0)
            while workerPool.isInFlight(targetID: "hung-ax") && Date() < waitDeadline {
                usleep(2_000)
            }
            XCTAssertFalse(workerPool.isInFlight(targetID: "hung-ax"))
        }

        XCTAssertEqual(breakerRegistry.openBreakers(), ["hung-ax"])
        XCTAssertEqual(workerPool.lateDiscardCount(), 3)

        let fastFail = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "ax-degraded-1",
                operation: JanusOperation.axTree,
                deadlineMs: 500,
                params: ["target": "hung-ax"]
            ),
            socketPath: socketPath,
            timeoutMs: 500
        )
        XCTAssertFalse(fastFail.response.ok)
        XCTAssertEqual(fastFail.response.error?.code, .targetDegraded)

        let health = try UnixSocketClient.send(
            request: JanusRequest(requestId: "ax-health-1", operation: JanusOperation.health),
            socketPath: socketPath,
            timeoutMs: 200
        )
        XCTAssertTrue(health.response.ok)
        if case .health(let report) = health.response.payload {
            XCTAssertEqual(report.status, "degraded")
            XCTAssertEqual(report.openBreakers, ["hung-ax"])
        } else {
            XCTFail("Expected health report")
        }
    }

    func testAXCannotCompleteMarksHangFailure() {
        let err = AXHelpers.mapAXError(.cannotComplete, context: "role")
        XCTAssertEqual(err.error.code, .targetDegraded)
        XCTAssertEqual(err.error.service, "Accessibility")
        XCTAssertEqual(err.error.detailCode, "ax_cannot_complete_role")
        XCTAssertTrue(err.isHangFailure)

        let disabled = AXHelpers.mapAXError(.apiDisabled, context: "role")
        XCTAssertEqual(disabled.error.code, .permissionRequired)
        XCTAssertFalse(disabled.isHangFailure)
    }
}
