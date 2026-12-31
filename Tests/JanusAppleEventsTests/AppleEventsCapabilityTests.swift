import Foundation
import JanusCapabilityAppleEvents
import JanusHostCore
import JanusPolicy
import JanusProtocol
import XCTest

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    var now: TimeInterval = 100.0
    func get() -> TimeInterval { lock.withLock { now } }
    func advance(_ dt: TimeInterval) { lock.withLock { now += dt } }
}

private final class MockAEPermissionChecker: AppleEventsPermissionChecker, @unchecked Sendable {
    private let lock = NSLock()
    var state: TCCState = .granted
    var detailCode: String?
    func setState(_ newState: TCCState, detailCode: String? = nil) {
        lock.withLock {
            state = newState
            self.detailCode = detailCode
        }
    }
    func checkPermission(bundleIdentifier: String?) -> CapabilityPreflight {
        let (s, d) = lock.withLock { (state, detailCode) }
        return CapabilityPreflight(
            state: s,
            service: "Automation",
            detailCode: d ?? (s == .granted ? nil : "automation_not_permitted")
        )
    }
}

private final class MockAEExecutor: AppleEventsExecutor, @unchecked Sendable {
    private let lock = NSLock()
    var callCount: Int = 0
    var handler: (@Sendable (AppleEventsQueryID, String, Int, DispatchTime) throws -> String)?

    func execute(
        query: AppleEventsQueryID,
        bundleIdentifier: String,
        timeoutSeconds: Int,
        deadline: DispatchTime
    ) throws -> String {
        let fn = lock.withLock { () -> (@Sendable (AppleEventsQueryID, String, Int, DispatchTime) throws -> String)? in
            callCount += 1
            return handler
        }
        if let fn {
            return try fn(query, bundleIdentifier, timeoutSeconds, deadline)
        }
        return "3"
    }
}

final class AppleEventsCapabilityTests: XCTestCase {
    private let target = AllowlistTarget(
        id: "ae-target",
        bundleIdentifier: "com.example.AETarget",
        allowedOperations: [JanusOperation.appleEventsQuery]
    )

    func testUnknownQueryIDRejected() {
        let provider = AppleEventsCapabilityProvider(
            executor: MockAEExecutor(),
            permissionChecker: MockAEPermissionChecker()
        )
        let req = JanusRequest(
            operation: JanusOperation.appleEventsQuery,
            params: ["target": target.id, "queryId": "arbitrary_script"]
        )
        XCTAssertThrowsError(try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))) { err in
            let capErr = err as? CapabilityError
            XCTAssertEqual(capErr?.error.code, .invalidRequest)
            XCTAssertEqual(capErr?.error.detailCode, "invalid_query_id")
        }
    }

    func testTemplateRejectsUnsafeBundleIdentifier() {
        XCTAssertThrowsError(try AppleEventsQueryID.runningState.buildTemplate(bundleIdentifier: "com.bad\"quote", timeoutSeconds: 2)) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
        }
        let template = try? AppleEventsQueryID.documentCount.buildTemplate(bundleIdentifier: "com.example.Notes", timeoutSeconds: 99)
        XCTAssertNotNil(template)
        XCTAssertTrue(template?.contains("with timeout of 4 seconds") == true)
    }

    func testPermissionRequiredBlocksUncachedAndCached() throws {
        let perms = MockAEPermissionChecker()
        let exec = MockAEExecutor()
        let cache = AppleEventsLRUCache(maxEntries: 8, ttlSeconds: 60.0)
        let provider = AppleEventsCapabilityProvider(executor: exec, permissionChecker: perms, cache: cache)

        let req = JanusRequest(
            operation: JanusOperation.appleEventsQuery,
            params: ["target": target.id, "queryId": AppleEventsQueryID.frontmostWindowCount.rawValue]
        )

        // First call succeeds and populates cache
        let first = try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))
        if case .appleEventsQuery(let res) = first.payload {
            XCTAssertEqual(res.value, "3")
            XCTAssertFalse(res.cached)
        } else {
            XCTFail("Expected appleEventsQuery payload")
        }

        // Revoke permission -> cached entry must NOT be served
        perms.setState(.required)
        XCTAssertThrowsError(try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .permissionRequired)
        }
    }

    func testLRUEvictionAndTTLExpiry() {
        let clock = FakeClock()
        let cache = AppleEventsLRUCache(maxEntries: 2, ttlSeconds: 5.0, clock: { clock.get() })

        cache.set(targetID: "t1", queryID: .frontmostWindowCount, value: "1")
        cache.set(targetID: "t2", queryID: .frontmostWindowCount, value: "2")
        XCTAssertEqual(cache.count, 2)

        // Touch t1 so t2 becomes least recently used
        XCTAssertEqual(cache.get(targetID: "t1", queryID: .frontmostWindowCount), "1")

        // Insert t3 -> t2 evicted
        cache.set(targetID: "t3", queryID: .frontmostWindowCount, value: "3")
        XCTAssertEqual(cache.count, 2)
        XCTAssertNil(cache.get(targetID: "t2", queryID: .frontmostWindowCount))
        XCTAssertEqual(cache.get(targetID: "t1", queryID: .frontmostWindowCount), "1")
        XCTAssertEqual(cache.get(targetID: "t3", queryID: .frontmostWindowCount), "3")

        // Advance past TTL -> entries expire
        clock.advance(5.0)
        XCTAssertNil(cache.get(targetID: "t1", queryID: .frontmostWindowCount))
        XCTAssertNil(cache.get(targetID: "t3", queryID: .frontmostWindowCount))
        XCTAssertEqual(cache.count, 0)
    }

    func testMockExecutionCachingAndTimeoutHangFlag() throws {
        let clock = FakeClock()
        let exec = MockAEExecutor()
        let cache = AppleEventsLRUCache(maxEntries: 4, ttlSeconds: 5.0, clock: { clock.get() })
        let provider = AppleEventsCapabilityProvider(
            executor: exec,
            permissionChecker: MockAEPermissionChecker(),
            cache: cache
        )

        let req = JanusRequest(
            operation: JanusOperation.appleEventsQuery,
            params: ["target": target.id, "queryId": AppleEventsQueryID.runningState.rawValue]
        )

        let res1 = try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))
        let res2 = try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))
        XCTAssertEqual(exec.callCount, 1)
        if case .appleEventsQuery(let r1) = res1.payload, case .appleEventsQuery(let r2) = res2.payload {
            XCTAssertFalse(r1.cached)
            XCTAssertTrue(r2.cached)
        } else {
            XCTFail("Expected appleEventsQuery payloads")
        }

        // Timeout maps to DEADLINE_EXCEEDED with isHangFailure == true
        exec.handler = { _, _, _, _ in
            throw CapabilityError(code: .deadlineExceeded, service: "Automation", detailCode: "apple_events_timeout", isHangFailure: true)
        }
        clock.advance(10.0)
        XCTAssertThrowsError(try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))) { err in
            let capErr = err as? CapabilityError
            XCTAssertEqual(capErr?.error.code, .deadlineExceeded)
            XCTAssertEqual(capErr?.isHangFailure, true)
        }
    }

    func testStoppedAppProcNotFoundHandling() throws {
        let perms = MockAEPermissionChecker()
        perms.setState(.unknown, detailCode: "proc_not_found")
        let exec = MockAEExecutor()
        let cache = AppleEventsLRUCache(maxEntries: 8, ttlSeconds: 60.0)
        // Seed a stale "true" value to prove stopped-app handling does not serve stale cache.
        cache.set(targetID: target.id, queryID: .runningState, value: "true")
        let provider = AppleEventsCapabilityProvider(executor: exec, permissionChecker: perms, cache: cache)

        let runningReq = JanusRequest(
            operation: JanusOperation.appleEventsQuery,
            params: ["target": target.id, "queryId": AppleEventsQueryID.runningState.rawValue]
        )
        let runningRes = try provider.execute(request: runningReq, target: target, deadline: .now() + .seconds(2))
        if case .appleEventsQuery(let res) = runningRes.payload {
            XCTAssertEqual(res.value, "false")
            XCTAssertFalse(res.cached)
        } else {
            XCTFail("Expected appleEventsQuery payload")
        }
        XCTAssertEqual(exec.callCount, 0)

        for query in [AppleEventsQueryID.frontmostWindowCount, AppleEventsQueryID.documentCount] {
            let req = JanusRequest(
                operation: JanusOperation.appleEventsQuery,
                params: ["target": target.id, "queryId": query.rawValue]
            )
            XCTAssertThrowsError(try provider.execute(request: req, target: target, deadline: .now() + .seconds(2))) { err in
                let capErr = err as? CapabilityError
                XCTAssertEqual(capErr?.error.code, .targetUnavailable)
                XCTAssertEqual(capErr?.error.detailCode, "proc_not_found")
            }
        }
    }

    func testGlobalPreflightReportsPerTargetUnknownInsteadOfGranted() {
        let global = SystemAppleEventsPermissionChecker().checkPermission(bundleIdentifier: nil)
        XCTAssertEqual(global.state, .unknown)
        XCTAssertEqual(global.service, "Automation")
        XCTAssertEqual(global.detailCode, "per_target_automation_only")

        let perms = MockAEPermissionChecker()
        perms.setState(.required)
        let provider = AppleEventsCapabilityProvider(executor: MockAEExecutor(), permissionChecker: perms)
        XCTAssertEqual(provider.preflight(for: target).state, .required)

        // proc_not_found delegates cleanly through PolicyEngine to execute() (which re-checks permission).
        perms.setState(.unknown, detailCode: "proc_not_found")
        let notRunningPre = provider.preflight(for: target)
        XCTAssertEqual(notRunningPre.state, .granted)
        XCTAssertEqual(notRunningPre.detailCode, "proc_not_found")
        XCTAssertEqual(
            PolicyEngine.evaluate(
                peerOK: 1,
                reqValid: 1,
                opKind: JanusOperation.opKind(for: JanusOperation.appleEventsQuery),
                targetAllowed: 1,
                sessionState: SessionState.unlockedAqua.rawValue,
                tccState: notRunningPre.state.rawValue
            ).allowed,
            true
        )
    }
}
