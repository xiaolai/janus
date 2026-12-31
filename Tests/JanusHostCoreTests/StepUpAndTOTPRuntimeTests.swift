import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport
import Security
import XCTest

private struct TestAllowPeer: PeerAuthenticator {
    func authenticate(socketFD: Int32) throws -> PeerIdentity {
        PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.lixiaolai.janus.cli",
            teamIdentifier: nil,
            requirementMatched: true
        )
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private final class MutableMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentNs: UInt64

    init(_ initialNs: UInt64 = 1_000_000_000_000) {
        self.currentNs = initialNs
    }

    func nowNs() -> UInt64 {
        lock.withLock { currentNs }
    }

    func advance(seconds: UInt64) {
        lock.withLock { currentNs += seconds * 1_000_000_000 }
    }
}

private final class SlowTOTPSeedStore: TOTPSeedStoring, @unchecked Sendable {
    private let inner = InMemoryTOTPSeedStore()
    private let delaySeconds: TimeInterval
    private let delayOnLoad: Bool
    private let delayOnHasSeed: Bool

    init(delayMs: Int, delayOnLoad: Bool = true, delayOnHasSeed: Bool = false) {
        self.delaySeconds = Double(delayMs) / 1000.0
        self.delayOnLoad = delayOnLoad
        self.delayOnHasSeed = delayOnHasSeed
    }

    func loadSeed() throws -> Data? {
        if delayOnLoad {
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        return try inner.loadSeed()
    }

    func saveSeed(_ seed: Data) throws {
        try inner.saveSeed(seed)
    }

    func deleteSeed() throws {
        try inner.deleteSeed()
    }

    func hasSeed() -> Bool {
        if delayOnHasSeed {
            Thread.sleep(forTimeInterval: delaySeconds)
        }
        return inner.hasSeed()
    }
}

private final class ThreadSafeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    func get() -> Int { lock.withLock { value } }
}

private final class StubTCCInspectProvider: CapabilityProvider, @unchecked Sendable {
    let descriptor = CapabilityDescriptor(
        name: JanusOperation.tccInspect,
        requiredService: "FullDiskAccess",
        readOnly: true,
        maxDeadlineMs: 5_000
    )

    var requiresAquaSession: Bool { false }
    var state: TCCState = .granted

    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: state, service: "FullDiskAccess")
    }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        CapabilityExecutionResult(payload: .tccInspect(TCCInspectResult(
            fdaGranted: state == .granted,
            databasesRead: ["user"],
            skippedDatabases: [],
            totalEntries: 1,
            entries: [
                TCCEntry(
                    scope: "user",
                    service: "kTCCServiceAccessibility",
                    client: "com.example.Orphan",
                    clientType: 0,
                    authValue: 2,
                    classification: "orphan",
                    reason: "bundle_missing",
                    resetSupported: true
                ),
            ],
            counts: ["orphan": 1, "active": 0],
            readOnly: true
        )))
    }
}

private final class StubTCCResetProvider: CapabilityProvider, @unchecked Sendable {
    let descriptor = CapabilityDescriptor(
        name: JanusOperation.tccReset,
        requiredService: nil,
        readOnly: false,
        maxDeadlineMs: 5_000
    )

    var requiresAquaSession: Bool { false }
    var seenParams: [String: String]?
    var callCount = 0

    func preflight() -> CapabilityPreflight { .granted }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        callCount += 1
        seenParams = request.params
        let service = request.params?["service"] ?? ""
        let bundleId = request.params?["bundleId"] ?? ""
        return CapabilityExecutionResult(payload: .tccReset(TCCResetResult(
            service: service,
            bundleId: bundleId,
            reset: true,
            method: "tccutil",
            exitCode: 0
        )))
    }
}

final class StepUpAndTOTPRuntimeTests: XCTestCase {
    func testRFC6238AppendixBOfficialSHA1Vectors() {
        let secret = Data("12345678901234567890".utf8)
        let vectors: [(TimeInterval, String)] = [
            (59, "94287082"),
            (1_111_111_109, "07081804"),
            (1_111_111_111, "14050471"),
            (1_234_567_890, "89005924"),
            (2_000_000_000, "69279037"),
            (20_000_000_000, "65353130"),
        ]
        for (ts, expected) in vectors {
            let actual = TOTPEngine.code(secret: secret, forDate: Date(timeIntervalSince1970: ts), digits: 8, period: 30)
            XCTAssertEqual(actual, expected, "Mismatch at timestamp \(ts)")
        }
    }

    func testBase32AndOtpauthURI() throws {
        let rfcVectors: [(String, String)] = [
            ("", ""),
            ("f", "MY"),
            ("fo", "MZXQ"),
            ("foo", "MZXW6"),
            ("foob", "MZXW6YQ"),
            ("fooba", "MZXW6YTB"),
            ("foobar", "MZXW6YTBOI"),
        ]
        for (plain, expected) in rfcVectors {
            let encoded = TOTPEngine.base32Encode(Data(plain.utf8))
            XCTAssertEqual(encoded, expected)
            if !expected.isEmpty {
                XCTAssertEqual(try TOTPEngine.base32Decode(expected), Data(plain.utf8))
                XCTAssertEqual(try TOTPEngine.base32Decode(expected.lowercased() + "==="), Data(plain.utf8))
            }
        }

        XCTAssertThrowsError(try TOTPEngine.base32Decode(""))
        XCTAssertThrowsError(try TOTPEngine.base32Decode("NOT!VALID"))
        XCTAssertThrowsError(try TOTPEngine.base32Decode("AAA")) // invalid length mod 8 == 3
        XCTAssertThrowsError(try TOTPEngine.base32Decode("MB")) // non-zero trailing pad bits

        let uri = TOTPEngine.otpauthURI(secretBase32: "MZXW6YTBOI", account: "admin@host", issuer: "Janus Host")
        XCTAssertTrue(uri.hasPrefix("otpauth://totp/Janus%20Host:admin%40host?"))
        XCTAssertTrue(uri.contains("secret=MZXW6YTBOI"))
        XCTAssertTrue(uri.contains("algorithm=SHA1"))
        XCTAssertTrue(uri.contains("digits=6"))
        XCTAssertTrue(uri.contains("period=30"))
    }

    func testTOTPVerifierSkewReplayAndFiveFailLockout() {
        let secret = Data("12345678901234567890".utf8)
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_010))
        let verifier = TOTPVerifier(clock: { clock.now() })

        let stepNow = TOTPEngine.timeStep(for: clock.now())
        let codePrev = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow - 1))
        let codeCurr = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow))
        let codeNext = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow + 1))
        let codeTooOld = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow - 2))
        let codeTooNew = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow + 2))

        // ±2 rejected
        XCTAssertEqual(verifier.verify(code: codeTooOld, secret: secret), .invalidCode(remainingAttempts: 4))
        XCTAssertEqual(verifier.verify(code: codeTooNew, secret: secret), .invalidCode(remainingAttempts: 3))

        // -1 accepted once, then replayed rejected; +0 accepted; -1 now older rejected
        XCTAssertEqual(verifier.verify(code: codePrev, secret: secret), .valid(matchedStep: stepNow - 1))
        XCTAssertEqual(verifier.failureCount(), 0)
        XCTAssertEqual(verifier.verify(code: codePrev, secret: secret), .replayed)
        XCTAssertEqual(verifier.verify(code: codeCurr, secret: secret), .valid(matchedStep: stepNow))
        XCTAssertEqual(verifier.verify(code: codePrev, secret: secret), .replayed)
        XCTAssertEqual(verifier.verify(code: codeNext, secret: secret), .valid(matchedStep: stepNow + 1))
        XCTAssertEqual(verifier.verify(code: codeCurr, secret: secret), .replayed)

        // 5 consecutive failures trigger 300s lockout (including malformed input)
        for expectedRemaining in [4, 3, 2, 1] {
            XCTAssertEqual(verifier.verify(code: "bad!", secret: secret), .invalidCode(remainingAttempts: expectedRemaining))
        }
        XCTAssertEqual(verifier.verify(code: "000000", secret: secret), .lockedOut(retryAfterSeconds: 300))
        XCTAssertTrue(verifier.isLockedOut())

        // Even advancing into a fresh step cannot bypass lockout
        clock.advance(seconds: 120)
        let freshDuringLockout = TOTPEngine.code(secret: secret, forDate: clock.now())
        guard case .lockedOut = verifier.verify(code: freshDuringLockout, secret: secret) else {
            return XCTFail("Expected lockout to block valid code")
        }

        // At 300s lockout lifts automatically
        clock.advance(seconds: 180)
        XCTAssertFalse(verifier.isLockedOut())
        let freshAfterLockout = TOTPEngine.code(secret: secret, forDate: clock.now())
        guard case .valid = verifier.verify(code: freshAfterLockout, secret: secret) else {
            return XCTFail("Expected valid code after lockout expiry")
        }
    }

    func testElevationLeaseStoreBoundsExpiryAndRevocation() throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mono = MutableMonotonicClock()
        let store = ElevationLeaseStore(clock: { clock.now() }, monotonicClock: { mono.nowNs() })

        // Bounds & scope enforced
        XCTAssertThrowsError(try store.grant(scope: "unknown.op", durationSeconds: 300))
        XCTAssertThrowsError(try store.grant(scope: JanusOperation.tccReset, durationSeconds: 59))
        XCTAssertThrowsError(try store.grant(scope: JanusOperation.tccReset, durationSeconds: 901))

        let l1 = try store.grant(scope: JanusOperation.tccReset, durationSeconds: 60)
        let l2 = try store.grant(scope: JanusOperation.tccReset, durationSeconds: 900)
        XCTAssertEqual(store.activeCount(), 2)
        XCTAssertTrue(store.hasActiveLease(for: JanusOperation.tccReset))

        // l1 expires at +60s while l2 remains
        clock.advance(seconds: 60)
        mono.advance(seconds: 60)
        XCTAssertEqual(store.activeCount(), 1)
        XCTAssertNil(store.activeLease(id: l1.leaseId, for: JanusOperation.tccReset))
        XCTAssertEqual(store.activeLease(id: l2.leaseId, for: JanusOperation.tccReset)?.leaseId, l2.leaseId)

        // Revoke single
        XCTAssertTrue(store.revoke(leaseId: l2.leaseId))
        XCTAssertFalse(store.revoke(leaseId: l2.leaseId))
        XCTAssertEqual(store.activeCount(), 0)

        // Revoke all
        _ = try store.grant(scope: JanusOperation.tccReset, durationSeconds: 120)
        _ = try store.grant(scope: JanusOperation.tccReset, durationSeconds: 240)
        XCTAssertEqual(store.revokeAll(), 2)
        XCTAssertEqual(store.activeCount(), 0)
    }

    func testElevationLeaseStoreBackwardWallClockJumpDoesNotExtendLease() throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mono = MutableMonotonicClock()
        let store = ElevationLeaseStore(clock: { clock.now() }, monotonicClock: { mono.nowNs() })

        let lease = try store.grant(scope: JanusOperation.tccReset, durationSeconds: 900)
        XCTAssertEqual(lease.remainingSeconds, 900)

        // Jump wall clock backward by 60s without advancing monotonic time.
        clock.advance(seconds: -60)
        XCTAssertEqual(store.activeLease(id: lease.leaseId, for: JanusOperation.tccReset)?.remainingSeconds, 900)

        // Advance monotonic clock to 899s while wall clock remains 60s behind issue time.
        mono.advance(seconds: 899)
        XCTAssertTrue(store.hasActiveLease(for: JanusOperation.tccReset))
        XCTAssertEqual(store.activeLease(id: lease.leaseId, for: JanusOperation.tccReset)?.remainingSeconds, 1)

        // At 900s monotonic elapsed, lease expires even though wall clock still reads +840s.
        mono.advance(seconds: 1)
        XCTAssertFalse(store.hasActiveLease(for: JanusOperation.tccReset))
        XCTAssertEqual(store.activeCount(), 0)
        XCTAssertNil(store.activeLease(id: lease.leaseId, for: JanusOperation.tccReset))
    }

    func testTOTPVerifierEnrollmentConfirmationPreventsImmediateReplay() {
        let secret = Data("12345678901234567890".utf8)
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_010))
        let verifier = TOTPVerifier(clock: { clock.now() })

        let stepNow = TOTPEngine.timeStep(for: clock.now())
        let codePrev = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow - 1))
        let codeCurr = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow))
        let codeNext = TOTPEngine.code(secret: secret, forCounter: UInt64(stepNow + 1))

        XCTAssertNil(verifier.verifyEnrollmentCode(code: "bad!", secret: secret))
        XCTAssertNil(verifier.verifyEnrollmentCode(code: codeCurr, secret: Data()))
        XCTAssertEqual(verifier.failureCount(), 0)

        let enrolledStep = verifier.verifyEnrollmentCode(code: codeCurr, secret: secret)
        XCTAssertEqual(enrolledStep, UInt64(stepNow))
        XCTAssertEqual(verifier.failureCount(), 0)
        XCTAssertNil(verifier.lastStep())

        verifier.reset(lastAcceptedStep: enrolledStep)
        XCTAssertEqual(verifier.verify(code: codeCurr, secret: secret), .replayed)
        XCTAssertEqual(verifier.verify(code: codePrev, secret: secret), .replayed)

        clock.advance(seconds: 30)
        XCTAssertEqual(verifier.verify(code: codeNext, secret: secret), .valid(matchedStep: stepNow + 1))
    }

    func testKeychainTOTPStoreInPlaceUpdateAndFailurePreservation() throws {
        let service = "com.lixiaolai.janus.totp.test.\(UUID().uuidString)"
        let store = KeychainTOTPStore(service: service)
        defer { try? store.deleteSeed() }

        let seed1 = Data(repeating: 0x11, count: 20)
        let seed2 = Data(repeating: 0x22, count: 20)
        let invalidSeed = Data(repeating: 0x33, count: 8)

        do {
            XCTAssertFalse(store.hasSeed())
            XCTAssertNil(try store.loadSeed())

            try store.saveSeed(seed1)
            XCTAssertTrue(store.hasSeed())
            XCTAssertEqual(try store.loadSeed(), seed1)

            // Replace in place via SecItemUpdate
            try store.saveSeed(seed2)
            XCTAssertTrue(store.hasSeed())
            XCTAssertEqual(try store.loadSeed(), seed2)

            // Failed replacement must preserve existing seed2
            XCTAssertThrowsError(try store.saveSeed(invalidSeed)) { error in
                XCTAssertEqual(error as? KeychainTOTPError, .invalidSeedLength(8))
            }
            XCTAssertEqual(try store.loadSeed(), seed2)

            try store.deleteSeed()
            XCTAssertFalse(store.hasSeed())
            XCTAssertNil(try store.loadSeed())
        } catch KeychainTOTPError.osStatus(let status) where status == errSecInteractionNotAllowed || status == errSecAuthFailed {
            throw XCTSkip("macOS login Keychain unavailable or locked (OSStatus \(status))")
        }
    }

    func testElevationRevokeEmptyLeaseIDFailsAndCallbacksFire() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let auditPath = dir.appendingPathComponent("audit.log").path
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let mono = MutableMonotonicClock()
        let runtime = JanusHostRuntime(
            socketPath: dir.appendingPathComponent("r.sock").path,
            allowlist: .empty,
            auditLog: try AuditLog(path: auditPath),
            authenticator: TestAllowPeer(),
            registry: CapabilityRegistry(providers: []),
            sessionProvider: StaticSessionStateProvider(.guiAbsent),
            totpStore: InMemoryTOTPSeedStore(),
            totpVerifier: TOTPVerifier(clock: { clock.now() }),
            leaseStore: ElevationLeaseStore(clock: { clock.now() }, monotonicClock: { mono.nowNs() })
        )
        let peer = try TestAllowPeer().authenticate(socketFD: -1)
        let callbackCount = ThreadSafeCounter()
        runtime.onElevationStateChanged = { callbackCount.increment() }

        let enrolled = try runtime.enrollTOTP()
        XCTAssertEqual(callbackCount.get(), 1)
        let secret = try TOTPEngine.base32Decode(enrolled.secretBase32)
        let code1 = TOTPEngine.code(secret: secret, forDate: clock.now())

        let grantResp = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(
                requestId: "gr-cb",
                operation: JanusOperation.elevationGrant,
                params: ["scope": JanusOperation.tccReset, "durationSeconds": "120", "totp": code1]
            )
        )
        XCTAssertTrue(grantResp.ok)
        XCTAssertEqual(callbackCount.get(), 2)
        guard case .elevationGrant(let granted) = grantResp.payload else {
            return XCTFail("Expected elevationGrant payload")
        }

        // Empty or whitespace leaseId/lease must return INVALID_REQUEST and preserve active lease
        for badParams in [
            ["leaseId": ""],
            ["leaseId": "   "],
            ["lease": ""],
            ["lease": "   "],
            ["leaseId": granted.lease.leaseId, "lease": ""],
        ] {
            let badResp = sendDirectWorker(
                runtime: runtime,
                peer: peer,
                request: JanusRequest(
                    requestId: "rev-bad",
                    operation: JanusOperation.elevationRevoke,
                    params: badParams
                )
            )
            XCTAssertFalse(badResp.ok)
            XCTAssertEqual(badResp.error?.code, .invalidRequest)
            XCTAssertEqual(badResp.error?.detailCode, "invalid_lease_id")
        }
        XCTAssertEqual(runtime.leaseStore.activeCount(), 1)
        XCTAssertEqual(callbackCount.get(), 2)

        // Revoking a valid lease fires callback
        let revOne = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(
                requestId: "rev-one",
                operation: JanusOperation.elevationRevoke,
                params: ["leaseId": granted.lease.leaseId]
            )
        )
        XCTAssertTrue(revOne.ok)
        XCTAssertEqual(runtime.leaseStore.activeCount(), 0)
        XCTAssertEqual(callbackCount.get(), 3)

        // Omitted leaseId revokes all active leases
        clock.advance(seconds: 30)
        let code2 = TOTPEngine.code(secret: secret, forDate: clock.now())
        _ = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(
                requestId: "gr-cb-2",
                operation: JanusOperation.elevationGrant,
                params: ["scope": JanusOperation.tccReset, "durationSeconds": "120", "totp": code2]
            )
        )
        XCTAssertEqual(callbackCount.get(), 4)
        let revAll = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(requestId: "rev-all", operation: JanusOperation.elevationRevoke)
        )
        XCTAssertTrue(revAll.ok)
        XCTAssertEqual(runtime.leaseStore.activeCount(), 0)
        XCTAssertEqual(callbackCount.get(), 5)

        // Direct runtime helpers & unenrollTOTP fire callbacks when mutating
        let l3 = try runtime.leaseStore.grant(scope: JanusOperation.tccReset, durationSeconds: 120)
        XCTAssertTrue(runtime.revokeElevationLease(id: l3.leaseId))
        XCTAssertEqual(callbackCount.get(), 6)
        XCTAssertFalse(runtime.revokeElevationLease(id: "lease-missing"))
        XCTAssertEqual(callbackCount.get(), 6)

        _ = try runtime.leaseStore.grant(scope: JanusOperation.tccReset, durationSeconds: 120)
        XCTAssertEqual(runtime.revokeAllElevationLeases(), 1)
        XCTAssertEqual(callbackCount.get(), 7)
        XCTAssertEqual(runtime.revokeAllElevationLeases(), 0)
        XCTAssertEqual(callbackCount.get(), 7)

        try runtime.unenrollTOTP()
        XCTAssertEqual(callbackCount.get(), 8)
    }

    func testElevationGrantAndTCCResetEnforceDeadlinesWithSlowSeedStore() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let auditPath = dir.appendingPathComponent("audit.log").path
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let slowStore = SlowTOTPSeedStore(delayMs: 80, delayOnLoad: true)
        let resetProvider = StubTCCResetProvider()
        let leaseStore = ElevationLeaseStore(clock: { clock.now() })
        let runtime = JanusHostRuntime(
            socketPath: dir.appendingPathComponent("slow.sock").path,
            allowlist: .empty,
            auditLog: try AuditLog(path: auditPath),
            authenticator: TestAllowPeer(),
            registry: CapabilityRegistry(providers: [resetProvider]),
            sessionProvider: StaticSessionStateProvider(.guiAbsent),
            totpStore: slowStore,
            totpVerifier: TOTPVerifier(clock: { clock.now() }),
            leaseStore: leaseStore
        )
        let peer = try TestAllowPeer().authenticate(socketFD: -1)
        let enrolled = try runtime.enrollTOTP()
        let secret = try TOTPEngine.base32Decode(enrolled.secretBase32)
        let code1 = TOTPEngine.code(secret: secret, forDate: clock.now())

        let grantResp = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(
                requestId: "gr-slow",
                operation: JanusOperation.elevationGrant,
                deadlineMs: 30,
                params: ["scope": JanusOperation.tccReset, "durationSeconds": "120", "totp": code1]
            )
        )
        XCTAssertFalse(grantResp.ok)
        XCTAssertEqual(grantResp.error?.code, .deadlineExceeded)
        XCTAssertEqual(grantResp.error?.detailCode, "elevation_deadline_exceeded")
        XCTAssertEqual(leaseStore.activeCount(), 0)

        clock.advance(seconds: 30)
        let code2 = TOTPEngine.code(secret: secret, forDate: clock.now())
        let resetResp = sendDirectWorker(
            runtime: runtime,
            peer: peer,
            request: JanusRequest(
                requestId: "rst-slow",
                operation: JanusOperation.tccReset,
                deadlineMs: 30,
                params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan", "totp": code2]
            )
        )
        XCTAssertFalse(resetResp.ok)
        XCTAssertEqual(resetResp.error?.code, .deadlineExceeded)
        XCTAssertEqual(resetProvider.callCount, 0)
    }

    private func sendDirectWorker(
        runtime: JanusHostRuntime,
        peer: PeerIdentity,
        request: JanusRequest
    ) -> JanusResponse {
        final class ResponseBox: @unchecked Sendable {
            var response: JanusResponse?
        }
        let box = ResponseBox()
        let exp = expectation(description: "worker reply \(request.requestId)")
        runtime.handleWorkerRequest(request, peer: peer) { serverReply in
            if let fd = serverReply.attachFD, fd >= 0 {
                close(fd)
            }
            box.response = serverReply.response
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
        return box.response!
    }

    func testHostRuntimeStepUpTCCAndAuditRedaction() throws {
        let dir = try makeShortTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("s.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let clock = MutableClock(Date(timeIntervalSince1970: 1_700_000_000))
        let seedStore = InMemoryTOTPSeedStore()
        let verifier = TOTPVerifier(clock: { clock.now() })
        let leaseStore = ElevationLeaseStore(clock: { clock.now() })
        let inspectProvider = StubTCCInspectProvider()
        let resetProvider = StubTCCResetProvider()

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: .empty,
            auditLog: try AuditLog(path: auditPath),
            authenticator: TestAllowPeer(),
            registry: CapabilityRegistry(providers: [inspectProvider, resetProvider]),
            sessionProvider: StaticSessionStateProvider(.guiAbsent), // headless SSH
            totpStore: seedStore,
            totpVerifier: verifier,
            leaseStore: leaseStore
        )
        try runtime.start()
        defer { runtime.stop() }

        // 1. tcc.inspect works headlessly (gui_absent) when FDA granted, fails closed otherwise
        let okInspect = try UnixSocketClient.send(
            request: JanusRequest(requestId: "tcc-ok-1", operation: JanusOperation.tccInspect),
            socketPath: socketPath
        ).response
        XCTAssertTrue(okInspect.ok)

        inspectProvider.state = .required
        let reqFDA = try UnixSocketClient.send(
            request: JanusRequest(requestId: "tcc-req-1", operation: JanusOperation.tccInspect),
            socketPath: socketPath
        ).response
        XCTAssertFalse(reqFDA.ok)
        XCTAssertEqual(reqFDA.error?.code, .permissionRequired)

        inspectProvider.state = .unknown
        let unkFDA = try UnixSocketClient.send(
            request: JanusRequest(requestId: "tcc-unk-1", operation: JanusOperation.tccInspect),
            socketPath: socketPath
        ).response
        XCTAssertFalse(unkFDA.ok)
        XCTAssertEqual(unkFDA.error?.code, .permissionUnknown)

        // 2. Before enrollment: HealthReport reports false/0; elevation.status succeeds; grant & reset fail closed
        let healthBefore = try UnixSocketClient.send(
            request: JanusRequest(requestId: "h-1", operation: JanusOperation.health),
            socketPath: socketPath
        ).response
        if case .health(let report) = healthBefore.payload {
            XCTAssertFalse(report.totpEnrolled)
            XCTAssertEqual(report.activeElevationLeases, 0)
        } else {
            return XCTFail("Expected health payload")
        }

        let unenrolledReset = try UnixSocketClient.send(
            request: JanusRequest(requestId: "rst-0", operation: JanusOperation.tccReset, params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan"]),
            socketPath: socketPath
        ).response
        XCTAssertFalse(unenrolledReset.ok)
        XCTAssertEqual(unenrolledReset.error?.code, .permissionRequired)

        let unenrolledGrant = try UnixSocketClient.send(
            request: JanusRequest(requestId: "gr-0", operation: JanusOperation.elevationGrant, params: ["totp": "123456"]),
            socketPath: socketPath
        ).response
        XCTAssertFalse(unenrolledGrant.ok)
        XCTAssertEqual(unenrolledGrant.error?.code, .permissionRequired)

        // 3. Enroll TOTP locally; never emit secret or codes into audit.log or responses
        let enrolled = try runtime.enrollTOTP()
        let secretData = try TOTPEngine.base32Decode(enrolled.secretBase32)
        let code1 = TOTPEngine.code(secret: secretData, forDate: clock.now())

        let grantResp = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "gr-1",
                operation: JanusOperation.elevationGrant,
                params: ["scope": JanusOperation.tccReset, "durationSeconds": "120", "totp": code1]
            ),
            socketPath: socketPath
        ).response
        XCTAssertTrue(grantResp.ok)
        let grantedLeaseID: String
        if case .elevationGrant(let gr) = grantResp.payload {
            XCTAssertTrue(gr.granted)
            grantedLeaseID = gr.lease.leaseId
        } else {
            return XCTFail("Expected elevationGrant payload")
        }

        // Replaying the same TOTP code must fail closed
        let replayResp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "gr-replay", operation: JanusOperation.elevationGrant, params: ["totp": code1]),
            socketPath: socketPath
        ).response
        XCTAssertFalse(replayResp.ok)
        XCTAssertEqual(replayResp.error?.code, .policyDenied)
        XCTAssertEqual(replayResp.error?.detailCode, "totp_replayed")

        // HealthReport reflects enrollment and active lease count
        let healthAfter = try UnixSocketClient.send(
            request: JanusRequest(requestId: "h-2", operation: JanusOperation.health),
            socketPath: socketPath
        ).response
        if case .health(let report) = healthAfter.payload {
            XCTAssertTrue(report.totpEnrolled)
            XCTAssertEqual(report.activeElevationLeases, 1)
        } else {
            return XCTFail("Expected health payload")
        }

        // Wrong explicit leaseId must NOT fall back to another valid lease
        let wrongLease = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "rst-wrong-lease",
                operation: JanusOperation.tccReset,
                params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan", "leaseId": "lease-nonexistent"]
            ),
            socketPath: socketPath
        ).response
        XCTAssertFalse(wrongLease.ok)
        XCTAssertEqual(wrongLease.error?.code, .policyDenied)

        // Valid lease authorizes tcc.reset and strips auth params before calling provider
        let resetWithLease = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "rst-lease",
                operation: JanusOperation.tccReset,
                params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan", "leaseId": grantedLeaseID]
            ),
            socketPath: socketPath
        ).response
        XCTAssertTrue(resetWithLease.ok)
        if case .tccReset(let res) = resetWithLease.payload {
            XCTAssertTrue(res.reset)
            XCTAssertEqual(res.usedLeaseId, grantedLeaseID)
        } else {
            return XCTFail("Expected tccReset payload")
        }
        XCTAssertNil(resetProvider.seenParams?["leaseId"])
        XCTAssertNil(resetProvider.seenParams?["totp"])

        // Revoke lease -> tcc.reset requires step-up again
        let revokeResp = try UnixSocketClient.send(
            request: JanusRequest(requestId: "rev-1", operation: JanusOperation.elevationRevoke, params: ["leaseId": grantedLeaseID]),
            socketPath: socketPath
        ).response
        XCTAssertTrue(revokeResp.ok)

        let afterRevoke = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "rst-after-rev",
                operation: JanusOperation.tccReset,
                params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan"]
            ),
            socketPath: socketPath
        ).response
        XCTAssertFalse(afterRevoke.ok)
        XCTAssertEqual(afterRevoke.error?.code, .policyDenied)

        // Direct fresh TOTP authorizes tcc.reset and is stripped before provider
        clock.advance(seconds: 30)
        let code2 = TOTPEngine.code(secret: secretData, forDate: clock.now())
        let resetWithTOTP = try UnixSocketClient.send(
            request: JanusRequest(
                requestId: "rst-totp",
                operation: JanusOperation.tccReset,
                params: ["service": "kTCCServiceAccessibility", "bundleId": "com.example.Orphan", "totp": code2]
            ),
            socketPath: socketPath
        ).response
        XCTAssertTrue(resetWithTOTP.ok)
        XCTAssertNil(resetProvider.seenParams?["totp"])

        // Audit log must NEVER contain raw TOTP codes, Base32 seed, or otpauth URI
        let auditContents = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertFalse(auditContents.contains(code1))
        XCTAssertFalse(auditContents.contains(code2))
        XCTAssertFalse(auditContents.contains(enrolled.secretBase32))
        XCTAssertFalse(auditContents.contains("otpauth://"))

        // Target-scoped op without allowlisted target stays denied
        let noTarget = try UnixSocketClient.send(
            request: JanusRequest(requestId: "wt-no-target", operation: JanusOperation.testWindowTitle),
            socketPath: socketPath
        ).response
        XCTAssertFalse(noTarget.ok)
        XCTAssertEqual(noTarget.error?.code, .policyDenied)
    }

    private func makeShortTempDir() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("jt-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(base.path, 0o700)
        return base
    }
}
