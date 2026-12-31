import CryptoKit
import Darwin
import Foundation
import JanusPolicy
import JanusProtocol
import XCTest

final class JanusPolicyTests: XCTestCase {
    private struct VectorFile: Decodable {
        let schema_version: Int
        let machines: [String]
        let counts: [String: Int]
        let cases: [VectorCase]
    }

    private struct VectorCase: Decodable {
        let machine: String
        let `in`: [UInt64]
        let out: [UInt64]
    }

    /// Real-Target Differential Replay: verifies SHA-256 of `vectors.json` against `vectors.json.sha256`
    /// and replays all 3,471 frozen vectors across all 6 proved functions against `JanusPolicy` with 0 divergence.
    func testDifferentialReplayAll3471Vectors() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // JanusPolicyTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let vectorsURL = repoRoot.appendingPathComponent("verification/policy/vectors.json")
        let shaURL = repoRoot.appendingPathComponent("verification/policy/vectors.json.sha256")

        let vectorsData = try Data(contentsOf: vectorsURL)
        let expectedSHALine = try String(contentsOf: shaURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedSHA = expectedSHALine.split(separator: " ").first.map(String.init) ?? ""
        let actualSHA = SHA256.hash(data: vectorsData).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(actualSHA, expectedSHA, "vectors.json SHA-256 mismatch!")

        let fixture = try JSONDecoder().decode(VectorFile.self, from: vectorsData)
        XCTAssertEqual(fixture.schema_version, 1)
        XCTAssertEqual(fixture.cases.count, 3471)

        var divergences = 0
        var counts: [String: Int] = [:]
        for (idx, row) in fixture.cases.enumerated() {
            counts[row.machine, default: 0] += 1
            let inp = row.in
            let actual: [UInt64]
            switch row.machine {
            case "policy":
                let res = PolicyEngine.evaluate(
                    peerOK: inp[0],
                    reqValid: inp[1],
                    opKind: inp[2],
                    targetAllowed: inp[3],
                    sessionState: inp[4],
                    tccState: inp[5]
                )
                actual = [res.allowed ? 1 : 0, res.errorCode, res.controlLane ? 1 : 0]
            case "circuit":
                let res = CircuitBreakerModel.step(
                    curState: inp[0],
                    event: inp[1],
                    failCount: inp[2],
                    threshold: inp[3],
                    backoffElapsed: inp[4]
                )
                actual = [res.valid ? 1 : 0, res.nextState, res.nextFailCount, res.rejectCode]
            case "admission":
                let res = AdmissionGate.check(
                    opKind: inp[0],
                    inFlight: inp[1],
                    cbState: inp[2]
                )
                actual = [res.allowed ? 1 : 0, res.errorCode]
            case "identity":
                let res = IdentityFence.check(
                    pidCount: inp[0],
                    shaMatch: inp[1],
                    genCurrent: inp[2],
                    genExpected: inp[3]
                )
                actual = [res.allowed ? 1 : 0, res.errorCode]
            case "readiness":
                let res = ReadinessEvaluator.evaluate(
                    sessionState: inp[0],
                    axTrust: inp[1],
                    sckState: inp[2],
                    openBreakers: inp[3]
                )
                actual = [res.state, res.readyForAX ? 1 : 0, res.readyForCapture ? 1 : 0]
            case "step_up":
                let res = StepUpGate.evaluate(
                    requiresStepUp: inp[0],
                    totpEnrolled: inp[1],
                    lockedOut: inp[2],
                    leaseValid: inp[3],
                    totpValid: inp[4]
                )
                actual = [res.allowed ? 1 : 0, res.errorCode]
            default:
                XCTFail("Unknown machine '\(row.machine)' at index \(idx)")
                return
            }

            if actual != row.out {
                divergences += 1
                if divergences <= 10 {
                    XCTFail("Divergence at case \(idx) (\(row.machine) \(inp)): got \(actual), want \(row.out)")
                }
            }
        }

        XCTAssertEqual(divergences, 0)
        XCTAssertEqual(counts, fixture.counts)
    }

    func testCircuitBreakerBackoffSchedule() {
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            var now: TimeInterval = 100.0
            func get() -> TimeInterval { lock.withLock { now } }
            func advance(_ dt: TimeInterval) { lock.withLock { now += dt } }
        }
        let clock = FakeClock()
        let cb = CircuitBreaker(threshold: 2, backoffSchedule: [5.0, 10.0, 30.0], clock: { clock.get() })

        XCTAssertEqual(cb.currentState(), .closed)
        cb.recordHangFailure()
        XCTAssertEqual(cb.currentState(), .closed)
        cb.recordHangFailure()
        XCTAssertEqual(cb.currentState(), .open)
        XCTAssertEqual(cb.snapshot().backoffSeconds, 5.0)
        XCTAssertEqual(cb.canAdmit(opKind: 2, inFlight: 0).errorCode, JanusErrorCode.targetDegraded.numericCode)

        // Control lane stays admitted even while breaker is Open
        XCTAssertTrue(cb.canAdmit(opKind: 0, inFlight: 1).allowed)

        // Before 5s elapsed -> still Open
        clock.advance(4.9)
        XCTAssertEqual(cb.currentState(), .open)

        // At 5s -> HalfOpen
        clock.advance(0.1)
        XCTAssertEqual(cb.currentState(), .halfOpen)

        // Probe fails -> Open again with 10s backoff
        cb.recordHangFailure()
        XCTAssertEqual(cb.currentState(), .open)
        XCTAssertEqual(cb.snapshot().backoffSeconds, 10.0)

        clock.advance(9.9)
        XCTAssertEqual(cb.currentState(), .open)
        clock.advance(0.1)
        XCTAssertEqual(cb.currentState(), .halfOpen)

        // Probe fails again -> Open with 30s backoff
        cb.recordHangFailure()
        XCTAssertEqual(cb.snapshot().backoffSeconds, 30.0)
        clock.advance(30.0)
        XCTAssertEqual(cb.currentState(), .halfOpen)

        // Probe succeeds -> Closed, backoff resets to 5s
        cb.recordSuccess()
        XCTAssertEqual(cb.currentState(), .closed)
        XCTAssertEqual(cb.snapshot().backoffSeconds, 5.0)

        // Threshold 0 fails closed immediately
        let zeroCB = CircuitBreaker(threshold: 0)
        XCTAssertEqual(zeroCB.currentState(), .open)
    }

    func testAllowlistLoaderSecurityChecks() throws {
        let dir = try makeTempDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validJSON = """
        {
          "version": 1,
          "policyVersion": "v1-test",
          "targets": [
            {
              "id": "fixture-app",
              "bundleIdentifier": "com.example.JanusTestTarget",
              "allowedOperations": ["test_window.title", "ax.tree"]
            }
          ]
        }
        """

        // Valid 0600 file loads cleanly
        let okFile = dir.appendingPathComponent("ok.json")
        try Data(validJSON.utf8).write(to: okFile)
        XCTAssertEqual(chmod(okFile.path, 0o600), 0)
        let cfg = try AllowlistLoader.load(from: okFile.path)
        XCTAssertEqual(cfg.policyVersion, "v1-test")
        XCTAssertEqual(cfg.targets.count, 1)
        XCTAssertTrue(cfg.isOperationAllowed("test_window.title", targetID: "fixture-app"))
        XCTAssertFalse(cfg.isOperationAllowed("capture", targetID: "fixture-app"))

        // 0644 rejected
        let mode644 = dir.appendingPathComponent("m644.json")
        try Data(validJSON.utf8).write(to: mode644)
        XCTAssertEqual(chmod(mode644.path, 0o644), 0)
        XCTAssertThrowsError(try AllowlistLoader.load(from: mode644.path)) { err in
            XCTAssertEqual(err as? AllowlistLoadError, .invalidPermissions(mode: 0o644))
        }

        // 0666 rejected
        let mode666 = dir.appendingPathComponent("m666.json")
        try Data(validJSON.utf8).write(to: mode666)
        XCTAssertEqual(chmod(mode666.path, 0o666), 0)
        XCTAssertThrowsError(try AllowlistLoader.load(from: mode666.path)) { err in
            XCTAssertEqual(err as? AllowlistLoadError, .invalidPermissions(mode: 0o666))
        }

        // Symlink rejected
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: okFile.path)
        XCTAssertThrowsError(try AllowlistLoader.load(from: link.path)) { err in
            XCTAssertEqual(err as? AllowlistLoadError, .symlinkForbidden)
        }

        // Unsupported version rejected
        let badVersion = """
        {"version": 2, "policyVersion": "v2", "targets": []}
        """
        XCTAssertThrowsError(try AllowlistLoader.parseAndValidate(data: Data(badVersion.utf8))) { err in
            XCTAssertEqual(err as? AllowlistLoadError, .unsupportedVersion(2))
        }

        // Shell metacharacters / traversal / bad op rejected
        for badID in ["bad;rm", "a|b", "$(id)", "../escape", "has space", "a\0b", "-leading"] {
            let payload: [String: Any] = [
                "version": 1,
                "policyVersion": "v1",
                "targets": [[
                    "id": badID,
                    "bundleIdentifier": "com.example.App",
                    "allowedOperations": ["test_window.title"],
                ]],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            XCTAssertThrowsError(try AllowlistLoader.parseAndValidate(data: data), "Should reject id '\(badID)'")
        }

        // Host-scoped operations cannot be attached to target allowlist entries.
        for hostOp in JanusOperation.hostScopedOperations {
            let cfgHost = AllowlistConfig(
                policyVersion: "v1",
                targets: [AllowlistTarget(
                    id: "fixture-app",
                    bundleIdentifier: "com.example.App",
                    allowedOperations: [hostOp]
                )]
            )
            XCTAssertThrowsError(try AllowlistLoader.validate(cfgHost), "Should reject host-scoped op '\(hostOp)' on target")
        }
    }

    func testAuditLogRedactionAndRotation() throws {
        let dir = try makeTempDir(permissions: 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logPath = dir.appendingPathComponent("audit.log").path
        let log = try AuditLog(path: logPath, maxBytes: 512, maxRotatedFiles: 2)

        // Attempt to inject secret-like canary strings into metadata fields
        let canary1 = "WINDOW TITLE SECRET_CANARY_999"
        let canary2 = "sk-live-secret=abc/def"
        let canary3 = "INVALID_RESULT_SECRET"
        let rec = AuditRecord(
            requestId: canary1,
            peerBundle: canary2,
            peerUID: 501,
            operation: "test_window.title",
            durationMs: 12,
            resultCode: canary3,
            policyVersion: "v1;evil"
        )
        try log.append(rec)

        var st = stat()
        XCTAssertEqual(lstat(logPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let rawContent = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertFalse(rawContent.contains(canary1))
        XCTAssertFalse(rawContent.contains(canary2))
        XCTAssertFalse(rawContent.contains(canary3))
        XCTAssertFalse(rawContent.contains("evil"))
        XCTAssertTrue(rawContent.contains("\"REDACTED\""))
        XCTAssertTrue(rawContent.contains("INTERNAL_ERROR"))

        // Trigger rotation
        for i in 0..<12 {
            try log.append(AuditRecord(
                requestId: "req-\(i)",
                peerBundle: "com.example.janus-cli",
                peerUID: 501,
                operation: "health",
                durationMs: i,
                resultCode: "OK",
                policyVersion: "v1"
            ))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(logPath).1"))
    }

    func testAttributionTokenValidationAndVerification() throws {
        let rawToken = "janus-tok-SUPER_SECRET_RAW_VALUE_9876"
        let digest = AttributionTokenStore.sha256Hex(of: rawToken)
        XCTAssertEqual(digest.count, 64)
        XCTAssertTrue(AllowlistLoader.isLowerHexSHA256(digest))
        XCTAssertTrue(AttributionTokenStore.constantTimeEqual(digest, digest))
        XCTAssertFalse(AttributionTokenStore.constantTimeEqual(digest, String(repeating: "0", count: 64)))

        let entry = AttributionTokenEntry(
            tokenId: "ci-runner-1",
            sha256: digest,
            label: "CI Runner 1",
            allowedOperations: [JanusOperation.testWindowTitle]
        )

        XCTAssertEqual(
            AttributionTokenStore.verify(rawToken: rawToken, operation: JanusOperation.testWindowTitle, entries: [entry]),
            entry
        )
        XCTAssertNil(
            AttributionTokenStore.verify(rawToken: rawToken, operation: JanusOperation.axTree, entries: [entry])
        )
        XCTAssertNil(
            AttributionTokenStore.verify(rawToken: "wrong-token", operation: JanusOperation.testWindowTitle, entries: [entry])
        )
        XCTAssertNil(
            AttributionTokenStore.verify(rawToken: rawToken, operation: JanusOperation.testWindowTitle, entries: nil)
        )
        XCTAssertNil(
            AttributionTokenStore.verify(rawToken: "", operation: JanusOperation.testWindowTitle, entries: [entry])
        )

        // Allowlist validation accepts valid entry and rejects duplicates, uppercase hex, bad tokenId, control op.
        let validConfig = AllowlistConfig(
            policyVersion: "v2",
            targets: [],
            attributionTokens: [entry]
        )
        XCTAssertNoThrow(try AllowlistLoader.validate(validConfig))

        let dupID = AllowlistConfig(
            policyVersion: "v2",
            targets: [],
            attributionTokens: [
                entry,
                AttributionTokenEntry(tokenId: "ci-runner-1", sha256: String(repeating: "a", count: 64), label: "Other"),
            ]
        )
        XCTAssertThrowsError(try AllowlistLoader.validate(dupID))

        let badSHA = AllowlistConfig(
            policyVersion: "v2",
            targets: [],
            attributionTokens: [
                AttributionTokenEntry(tokenId: "t2", sha256: digest.uppercased(), label: "Bad SHA"),
            ]
        )
        XCTAssertThrowsError(try AllowlistLoader.validate(badSHA))

        let controlOp = AllowlistConfig(
            policyVersion: "v2",
            targets: [],
            attributionTokens: [
                AttributionTokenEntry(tokenId: "t3", sha256: digest, label: "Control", allowedOperations: [JanusOperation.health]),
            ]
        )
        XCTAssertThrowsError(try AllowlistLoader.validate(controlOp))

        // AuditRecord accepts safe attributionId and strips unsafe values.
        let safeRec = AuditRecord(
            requestId: "req-1",
            peerBundle: "com.example.cli",
            peerUID: 501,
            operation: JanusOperation.testWindowTitle,
            durationMs: 1,
            resultCode: "OK",
            policyVersion: "v2",
            attributionId: "ci-runner-1"
        )
        XCTAssertEqual(safeRec.attributionId, "ci-runner-1")

        let unsafeRec = AuditRecord(
            requestId: "req-2",
            peerBundle: "com.example.cli",
            peerUID: 501,
            operation: JanusOperation.testWindowTitle,
            durationMs: 1,
            resultCode: "OK",
            policyVersion: "v2",
            attributionId: "bad token=secret"
        )
        XCTAssertNil(unsafeRec.attributionId)
    }

    func testAllowlistWorkspaceRootDenials() {
        let denied = [
            "/",
            "/System",
            "/System/Library",
            "/Library",
            "/Library/Preferences",
            "/usr",
            "/usr/local",
            "/bin",
            "/sbin",
            "/etc",
            "/private/etc",
            "/private/etc/hosts",
            "/var",
            "/private/var",
            "/dev",
            "/Volumes",
            "/Volumes/External",
            "/tmp/a/../b",
            "/tmp/a/./b",
            "/tmp/user/.ssh",
            "/tmp/user/.gnupg/keys",
            "/tmp/user/.aws",
            "/tmp/user/.env",
            "/tmp/user/.ENV.local",
            "/tmp/user/.git/hooks",
            "/tmp/user/.kube",
            "/tmp/user/.docker",
            "/tmp/user/.netrc",
            "/tmp/user/Library/Keychains/login.keychain-db",
            "/tmp/user/Library/Application Support/Janus",
            "/tmp/user/library/logs/janus/audit.log",
            "/tmp/com.apple.TCC/TCC.db",
            "relative/path",
            "/tmp/nul\0byte",
        ]
        for path in denied {
            XCTAssertFalse(AllowlistLoader.isAllowedWorkspaceRoot(path), "Expected denied workspace root: \(path)")
        }

        XCTAssertTrue(AllowlistLoader.isAllowedWorkspaceRoot("/var/folders/xx/yy/T/ws"))
        XCTAssertTrue(AllowlistLoader.isAllowedWorkspaceRoot("/private/var/folders/xx/yy/T/ws"))
        XCTAssertTrue(AllowlistLoader.isAllowedWorkspaceRoot("/tmp/janus-workspace"))
    }

    private func makeTempDir(permissions: mode_t) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("jp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: permissions]
        )
        chmod(url.path, permissions)
        return url
    }
}
