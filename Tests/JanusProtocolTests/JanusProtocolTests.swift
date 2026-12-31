@testable import JanusProtocol
import XCTest

final class JanusProtocolTests: XCTestCase {
    func testErrorCodeNumericMappingComplete() {
        XCTAssertNil(JanusErrorCode(numericCode: 0))
        XCTAssertEqual(JanusErrorCode.okCode, 0)

        let expected: [(UInt64, JanusErrorCode, Int32)] = [
            (1, .policyDenied, 10),
            (2, .permissionRequired, 11),
            (3, .permissionUnknown, 11),
            (4, .sessionLocked, 12),
            (5, .guiAbsent, 12),
            (6, .hostUnavailable, 12),
            (7, .targetUnavailable, 13),
            (8, .targetBusy, 14),
            (9, .targetDegraded, 14),
            (10, .deadlineExceeded, 15),
            (11, .approvalExpiring, 16),
            (12, .pickerStalled, 16),
            (13, .invalidRequest, 2),
            (14, .peerRejected, 77),
            (15, .internalError, 1),
        ]

        XCTAssertEqual(expected.count, JanusErrorCode.allCases.count)
        for (code, errorCase, exitCode) in expected {
            XCTAssertEqual(errorCase.numericCode, code)
            XCTAssertEqual(JanusErrorCode(numericCode: code), errorCase)
            XCTAssertEqual(errorCase.cliExitCode, exitCode)
        }
        XCTAssertNil(JanusErrorCode(numericCode: 16))
        XCTAssertNil(JanusErrorCode(numericCode: .max))
    }

    func testFrameCodecBounds() throws {
        // 0 bytes rejected
        XCTAssertThrowsError(try FrameCodec.encode(Data())) { err in
            XCTAssertEqual(err as? FrameCodecError, .emptyFrame)
        }
        XCTAssertThrowsError(try FrameCodec.validateLength(0)) { err in
            XCTAssertEqual(err as? FrameCodecError, .emptyFrame)
        }

        // Exact 1 MiB accepted
        let oneMiB = Data(repeating: 0x61, count: FrameCodec.maxFrameBytes)
        let encodedMax = try FrameCodec.encode(oneMiB)
        XCTAssertEqual(encodedMax.count, FrameCodec.headerSize + FrameCodec.maxFrameBytes)
        let decodedMax = try FrameCodec.decodeFrame(from: encodedMax)
        XCTAssertEqual(decodedMax.payload.count, FrameCodec.maxFrameBytes)
        XCTAssertEqual(decodedMax.consumed, encodedMax.count)

        // 1 MiB + 1 rejected
        let tooLarge = Data(repeating: 0x61, count: FrameCodec.maxFrameBytes + 1)
        XCTAssertThrowsError(try FrameCodec.encode(tooLarge)) { err in
            XCTAssertEqual(
                err as? FrameCodecError,
                .frameTooLarge(actual: FrameCodec.maxFrameBytes + 1, max: FrameCodec.maxFrameBytes)
            )
        }
        XCTAssertThrowsError(try FrameCodec.validateLength(UInt32(FrameCodec.maxFrameBytes + 1)))

        // Truncated header & payload
        XCTAssertThrowsError(try FrameCodec.decodeFrame(from: Data([0x00, 0x00]))) { err in
            XCTAssertEqual(err as? FrameCodecError, .truncatedHeader(actual: 2))
        }
        let partial = Data([0x00, 0x00, 0x00, 0x0A, 0x61, 0x62])
        XCTAssertThrowsError(try FrameCodec.decodeFrame(from: partial)) { err in
            XCTAssertEqual(err as? FrameCodecError, .truncatedPayload(expected: 10, actual: 2))
        }

        // Invalid UTF-8 & invalid JSON
        XCTAssertThrowsError(try FrameCodec.decodeJSON(JanusRequest.self, from: Data([0xFF, 0xFE]))) { err in
            XCTAssertEqual(err as? FrameCodecError, .invalidUTF8)
        }
        XCTAssertThrowsError(try FrameCodec.decodeJSON(JanusRequest.self, from: Data("{bad".utf8))) { err in
            guard case .invalidJSON = err as? FrameCodecError else {
                return XCTFail("Expected invalidJSON, got \(err)")
            }
        }
    }

    func testSchemaRoundtrips() throws {
        let req = JanusRequest(
            requestId: "req-123",
            operation: JanusOperation.testWindowTitle,
            deadlineMs: 2500,
            params: ["target": "fixture-app"]
        )
        let reqFrame = try FrameCodec.encodeJSON(req)
        let decodedReqFrame = try FrameCodec.decodeFrame(from: reqFrame)
        let decodedReq = try FrameCodec.decodeJSON(JanusRequest.self, from: decodedReqFrame.payload)
        XCTAssertEqual(decodedReq, req)

        let readiness = ReadinessReport(
            sessionState: "unlocked_aqua",
            permissions: ["Accessibility": "granted", "ScreenCapture": "required"],
            capabilities: [
                CapabilityStatus(name: "test_window.title", status: "ready", requiredService: "Accessibility", readOnly: true),
            ]
        )
        let health = HealthReport(
            status: "ok",
            hostVersion: "0.1.0",
            policyVersion: "v1",
            uptimeMs: 42,
            openBreakers: [],
            readiness: readiness
        )
        let resp = JanusResponse.success(
            requestId: "req-123",
            operation: JanusOperation.health,
            policyVersion: "v1",
            durationMs: 3,
            payload: .health(health)
        )
        let respFrame = try FrameCodec.encodeJSON(resp)
        let decodedResp = try FrameCodec.decodeJSON(
            JanusResponse.self,
            from: try FrameCodec.decodeFrame(from: respFrame).payload
        )
        XCTAssertEqual(decodedResp, resp)

        let node = AXTreeNode(
            identifier: "toggle.1",
            title: "Enable",
            role: "AXCheckBox",
            bounds: AXBounds(x: 10, y: 20, width: 100, height: 24),
            isEnabled: true,
            hasKeyboardFocus: false,
            toggleState: "unknown",
            hasActiveSheet: true,
            children: []
        )
        let treeResp = JanusResponse.success(
            requestId: "req-tree",
            operation: JanusOperation.axTree,
            policyVersion: "v1",
            durationMs: 7,
            payload: .axTree(node)
        )
        let treeDecoded = try FrameCodec.decodeJSON(
            JanusResponse.self,
            from: try FrameCodec.decodeFrame(from: try FrameCodec.encodeJSON(treeResp)).payload
        )
        XCTAssertEqual(treeDecoded, treeResp)

        // Expanded v0.4.0 operation kinds map to canonical 0..17, unknown maps to 18.
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.health), 0)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.capabilitiesList), 1)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.testWindowTitle), 2)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.axTree), 3)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.capture), 4)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.appleEventsQuery), 5)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.workspaceRead), 6)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.workspaceWrite), 7)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.inputSend), 8)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.windowsList), 9)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.workspaceList), 10)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.workspaceStat), 11)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.tccInspect), 12)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.tccOrphans), 13)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.tccReset), 14)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.elevationGrant), 15)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.elevationStatus), 16)
        XCTAssertEqual(JanusOperation.opKind(for: JanusOperation.elevationRevoke), 17)
        XCTAssertEqual(JanusOperation.opKind(for: "nonexistent.op"), 18)

        // Backwards-compatible HealthReport decode when targetIds, totpEnrolled, activeElevationLeases are absent.
        let legacyHealthJSON = Data(#"{"status":"ok","hostVersion":"0.2.1","policyVersion":"v1","uptimeMs":5,"openBreakers":[]}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(HealthReport.self, from: legacyHealthJSON)
        XCTAssertEqual(decodedLegacy.targetIds, [])
        XCTAssertFalse(decodedLegacy.totpEnrolled)
        XCTAssertEqual(decodedLegacy.activeElevationLeases, 0)

        // AXTreeNode stable ref roundtrip.
        let refNode = AXTreeNode(
            ref: "0/1/2",
            identifier: "btn.ok",
            title: "OK",
            role: "AXButton",
            bounds: AXBounds(x: 1, y: 2, width: 30, height: 20),
            isEnabled: true,
            hasKeyboardFocus: false
        )
        let refResp = JanusResponse.success(requestId: "r-ref", operation: JanusOperation.axTree, policyVersion: "v3", durationMs: 1, payload: .axTree(refNode))
        let refDecoded = try FrameCodec.decodeJSON(JanusResponse.self, from: try FrameCodec.decodeFrame(from: try FrameCodec.encodeJSON(refResp)).payload)
        XCTAssertEqual(refDecoded, refResp)

        let sampleLease = ElevationLeaseSummary(
            leaseId: "lease-abc123",
            scope: JanusOperation.tccReset,
            issuedAt: "2026-12-31T00:00:00.000Z",
            expiresAt: "2026-12-31T00:05:00.000Z",
            remainingSeconds: 300
        )
        let payloads: [JanusPayload] = [
            .appleEventsQuery(AppleEventsQueryResult(targetId: "t1", queryId: "running_state", value: "true", cached: false)),
            .workspaceRead(WorkspaceReadResult(targetId: "t1", relativePath: "a.txt", bytes: 2, sha256: String(repeating: "a", count: 64), contentBase64: "aGk=")),
            .workspaceWrite(WorkspaceWriteResult(targetId: "t1", relativePath: "a.txt", bytes: 2, sha256: String(repeating: "a", count: 64))),
            .workspaceList(WorkspaceListResult(targetId: "t1", relativePath: ".", entries: [WorkspaceListEntry(name: "a.txt", isDirectory: false, isSymlink: false, size: 2)], truncated: false)),
            .workspaceStat(WorkspaceStatResult(targetId: "t1", relativePath: "a.txt", size: 2, sha256: String(repeating: "b", count: 64), isRegularFile: true, mtime: 1234.5)),
            .windowsList(WindowsListResult(targetId: "t1", pid: 42, launchGeneration: "42-1", windows: [WindowListEntry(windowId: 99, title: "Main", bounds: AXBounds(x: 0, y: 0, width: 800, height: 600), isOnScreen: true)])),
            .inputSend(InputSendResult(targetId: "t1", action: "click", eventsSent: 2)),
            .health(HealthReport(status: "ok", hostVersion: "0.4.0", policyVersion: "v3", uptimeMs: 10, openBreakers: [], targetIds: ["alpha", "beta"], totpEnrolled: true, activeElevationLeases: 1)),
            .tccInspect(TCCInspectResult(
                fdaGranted: true,
                databasesRead: ["user", "system"],
                skippedDatabases: [],
                totalEntries: 1,
                entries: [TCCEntry(scope: "user", service: "kTCCServiceAccessibility", client: "com.example.Old", clientType: 0, authValue: 2, authReason: 2, lastModified: 1700000000, classification: "orphan", reason: "bundle_missing", resolvedPath: nil, requirement: nil, resetSupported: true, settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")],
                counts: ["orphan": 1, "active": 0],
                readOnly: true
            )),
            .tccReset(TCCResetResult(service: "kTCCServiceAccessibility", bundleId: "com.example.Old", reset: true, method: "tccutil", exitCode: 0, settingsPaneURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility", usedLeaseId: "lease-abc123")),
            .elevationGrant(ElevationGrantResult(granted: true, lease: sampleLease)),
            .elevationStatus(ElevationStatusResult(totpEnrolled: true, lockedOut: false, lockoutRemainingSeconds: 0, activeLeases: [sampleLease])),
            .elevationRevoke(ElevationRevokeResult(revokedCount: 1, leaseId: "lease-abc123", activeLeaseCount: 0)),
        ]
        for payload in payloads {
            let r = JanusResponse.success(requestId: "r-c", operation: JanusOperation.health, policyVersion: "v2", durationMs: 1, payload: payload)
            let d = try FrameCodec.decodeJSON(JanusResponse.self, from: try FrameCodec.decodeFrame(from: try FrameCodec.encodeJSON(r)).payload)
            XCTAssertEqual(d, r)
        }
    }

    func testSocketPathValidation() throws {
        XCTAssertThrowsError(try JanusSocketPath.validate("")) { err in
            XCTAssertEqual(err as? SocketPathError, .empty)
        }
        XCTAssertThrowsError(try JanusSocketPath.validate("relative/janus.sock")) { err in
            XCTAssertEqual(err as? SocketPathError, .notAbsolute)
        }
        XCTAssertThrowsError(try JanusSocketPath.validate("/var/run/../janus.sock")) { err in
            XCTAssertEqual(err as? SocketPathError, .containsTraversal)
        }
        XCTAssertThrowsError(try JanusSocketPath.validate("/tmp/janus.sock")) { err in
            XCTAssertEqual(err as? SocketPathError, .temporaryDirectoryForbidden)
        }
        XCTAssertThrowsError(try JanusSocketPath.validate("/private/tmp/janus.sock")) { err in
            XCTAssertEqual(err as? SocketPathError, .temporaryDirectoryForbidden)
        }
        XCTAssertThrowsError(try JanusSocketPath.validate("/var/folders/a\0b.sock")) { err in
            XCTAssertEqual(err as? SocketPathError, .containsNUL)
        }

        // Exact 104 bytes rejected, 103 bytes accepted
        let path104 = "/" + String(repeating: "a", count: 103)
        XCTAssertEqual(path104.utf8.count, 104)
        XCTAssertThrowsError(try JanusSocketPath.validate(path104)) { err in
            XCTAssertEqual(err as? SocketPathError, .exceedsSunPathLimit(actual: 104, limit: 104))
        }
        let path103 = "/" + String(repeating: "a", count: 102)
        XCTAssertEqual(try JanusSocketPath.validate(path103), path103)

        // Internal override permits /tmp strictly for unit-test verification
        XCTAssertEqual(try JanusSocketPath.validate("/tmp/janus.sock", allowTemporaryOverride: true), "/tmp/janus.sock")
    }
}
