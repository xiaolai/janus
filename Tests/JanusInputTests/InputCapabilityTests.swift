import Foundation
import JanusCapabilityInput
import JanusHostCore
import JanusPolicy
import JanusProtocol
import XCTest

private final class MockEnvGate: InputEnvironmentGating, @unchecked Sendable {
    var allowed: Bool
    init(allowed: Bool) { self.allowed = allowed }
    func isAllowed() -> Bool { allowed }
}

private final class MockPermChecker: InputPermissionChecking, @unchecked Sendable {
    var state: TCCState
    init(state: TCCState = .granted) { self.state = state }
    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: state, service: "PostEvent", detailCode: state == .granted ? nil : "post_event_access_required")
    }
}

private final class MockEventPoster: InputEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    var clicks: [(Double, Double, InputMouseButton)] = []
    var keys: [(UInt16, [InputModifier])] = []
    var textChunks: [[UniChar]] = []
    var shouldTimeout = false

    func postClick(x: Double, y: Double, button: InputMouseButton, deadline: DispatchTime) throws -> Int {
        if lock.withLock({ shouldTimeout }) {
            throw CapabilityError(code: .deadlineExceeded, service: "PostEvent", detailCode: "input_deadline_exceeded", isHangFailure: true)
        }
        lock.withLock { clicks.append((x, y, button)) }
        return 2
    }

    func postKey(keyCode: UInt16, modifiers: [InputModifier], deadline: DispatchTime) throws -> Int {
        if lock.withLock({ shouldTimeout }) {
            throw CapabilityError(code: .deadlineExceeded, service: "PostEvent", detailCode: "input_deadline_exceeded", isHangFailure: true)
        }
        lock.withLock { keys.append((keyCode, modifiers)) }
        return 2
    }

    func postTextChunks(_ chunks: [[UniChar]], deadline: DispatchTime) throws -> Int {
        if lock.withLock({ shouldTimeout }) {
            throw CapabilityError(code: .deadlineExceeded, service: "PostEvent", detailCode: "input_deadline_exceeded", isHangFailure: true)
        }
        lock.withLock { textChunks.append(contentsOf: chunks) }
        return chunks.count * 2
    }
}

final class InputCapabilityTests: XCTestCase {
    private let enabledTarget = AllowlistTarget(
        id: "inp-target",
        bundleIdentifier: "com.example.InputTarget",
        allowedOperations: [JanusOperation.inputSend],
        allowSyntheticInput: true
    )

    private let disabledTarget = AllowlistTarget(
        id: "inp-disabled",
        bundleIdentifier: "com.example.InputTarget",
        allowedOperations: [JanusOperation.inputSend],
        allowSyntheticInput: nil
    )

    func testDualFenceEnforcement() throws {
        let poster = MockEventPoster()
        let perms = MockPermChecker(state: .granted)

        // Flag off & not in VM -> denied
        let closedGate = InputEnvironmentGate(flagEnabled: false, vmDetector: { false })
        let closedProvider = InputCapabilityProvider(environmentGate: closedGate, permissionChecker: perms, poster: poster)
        let clickReq = JanusRequest(
            operation: JanusOperation.inputSend,
            params: ["target": enabledTarget.id, "action": "click", "x": "10", "y": "20"]
        )
        XCTAssertThrowsError(try closedProvider.execute(request: clickReq, target: enabledTarget, deadline: .now() + .seconds(2))) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "synthetic_input_env_disabled")
        }

        // Target allowSyntheticInput != true -> denied even with host gate open
        let openGate = InputEnvironmentGate(flagEnabled: true, vmDetector: { false })
        let openProvider = InputCapabilityProvider(environmentGate: openGate, permissionChecker: perms, poster: poster)
        XCTAssertThrowsError(try openProvider.execute(request: clickReq, target: disabledTarget, deadline: .now() + .seconds(2))) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .policyDenied)
            XCTAssertEqual((err as? CapabilityError)?.error.detailCode, "target_synthetic_input_disabled")
        }

        // VM detected (even with flag off) + target opted in -> allowed
        let vmGate = InputEnvironmentGate(flagEnabled: false, vmDetector: { true })
        let vmProvider = InputCapabilityProvider(environmentGate: vmGate, permissionChecker: perms, poster: poster)
        let res = try vmProvider.execute(request: clickReq, target: enabledTarget, deadline: .now() + .seconds(2))
        if case .inputSend(let sent) = res.payload {
            XCTAssertEqual(sent.eventsSent, 2)
            XCTAssertEqual(sent.action, "click")
        } else {
            XCTFail("Expected inputSend payload")
        }
    }

    func testPermissionRequiredRefused() {
        let provider = InputCapabilityProvider(
            environmentGate: MockEnvGate(allowed: true),
            permissionChecker: MockPermChecker(state: .required),
            poster: MockEventPoster()
        )
        let req = JanusRequest(
            operation: JanusOperation.inputSend,
            params: ["target": enabledTarget.id, "action": "key", "keyCode": "36"]
        )
        XCTAssertThrowsError(try provider.execute(request: req, target: enabledTarget, deadline: .now() + .seconds(2))) { err in
            XCTAssertEqual((err as? CapabilityError)?.error.code, .permissionRequired)
        }
    }

    func testUTF16SurrogatePairSafeChunking() {
        let sample = "a😀b你好🚀🌍z🎉test🔥"
        for limit in [2, 3, 4, 5, 7, 20] {
            let chunks = InputCapabilityProvider.chunkUTF16SurrogateSafe(sample, maxCodeUnits: limit)
            XCTAssertFalse(chunks.isEmpty)
            for chunk in chunks {
                XCTAssertLessThanOrEqual(chunk.count, limit)
                if let last = chunk.last {
                    XCTAssertFalse(last >= 0xD800 && last <= 0xDBFF, "Split high surrogate at end of chunk (limit=\(limit))")
                }
                if let first = chunk.first {
                    XCTAssertFalse(first >= 0xDC00 && first <= 0xDFFF, "Split low surrogate at start of chunk (limit=\(limit))")
                }
            }
            let reconstructed = String(decoding: chunks.flatMap { $0 }, as: UTF16.self)
            XCTAssertEqual(reconstructed, sample)
        }
        XCTAssertTrue(InputCapabilityProvider.chunkUTF16SurrogateSafe("").isEmpty)
    }

    func testValidationAndTimeout() throws {
        let poster = MockEventPoster()
        let provider = InputCapabilityProvider(
            environmentGate: MockEnvGate(allowed: true),
            permissionChecker: MockPermChecker(state: .granted),
            poster: poster
        )

        let invalidRequests: [[String: String]] = [
            ["target": enabledTarget.id, "action": "click", "x": "-1", "y": "10"],
            ["target": enabledTarget.id, "action": "click", "x": "20000", "y": "10"],
            ["target": enabledTarget.id, "action": "click", "x": "nan", "y": "10"],
            ["target": enabledTarget.id, "action": "click", "x": "inf", "y": "10"],
            ["target": enabledTarget.id, "action": "click", "x": "10", "y": "10", "button": "middle"],
            ["target": enabledTarget.id, "action": "key", "keyCode": "128"],
            ["target": enabledTarget.id, "action": "key", "keyCode": "-1"],
            ["target": enabledTarget.id, "action": "key", "keyCode": "12", "modifiers": "command,bogus"],
            ["target": enabledTarget.id, "action": "text", "text": ""],
            ["target": enabledTarget.id, "action": "text", "text": "bad\nline"],
            ["target": enabledTarget.id, "action": "text", "text": "bad\0nul"],
            ["target": enabledTarget.id, "action": "text", "text": String(repeating: "a", count: 257)],
            ["target": enabledTarget.id, "action": "unknown"],
        ]
        for params in invalidRequests {
            let req = JanusRequest(operation: JanusOperation.inputSend, params: params)
            XCTAssertThrowsError(try provider.execute(request: req, target: enabledTarget, deadline: .now() + .seconds(2)), "Expected rejection for \(params)") { err in
                XCTAssertEqual((err as? CapabilityError)?.error.code, .invalidRequest)
            }
        }

        // Valid emoji/CJK text succeeds and preserves surrogate pairs
        let textReq = JanusRequest(
            operation: JanusOperation.inputSend,
            params: ["target": enabledTarget.id, "action": "text", "text": "Hello 世界 😀"]
        )
        let res = try provider.execute(request: textReq, target: enabledTarget, deadline: .now() + .seconds(2))
        if case .inputSend(let sent) = res.payload {
            XCTAssertEqual(sent.action, "text")
            XCTAssertEqual(sent.eventsSent, 2)
        } else {
            XCTFail("Expected inputSend payload")
        }

        // Already-expired deadline -> DEADLINE_EXCEEDED + isHangFailure
        XCTAssertThrowsError(try provider.execute(
            request: JanusRequest(operation: JanusOperation.inputSend, params: ["target": enabledTarget.id, "action": "key", "keyCode": "36"]),
            target: enabledTarget,
            deadline: .now() - .milliseconds(10)
        )) { err in
            let capErr = err as? CapabilityError
            XCTAssertEqual(capErr?.error.code, .deadlineExceeded)
            XCTAssertEqual(capErr?.isHangFailure, true)
        }

        // Poster timeout -> DEADLINE_EXCEEDED + isHangFailure
        poster.shouldTimeout = true
        XCTAssertThrowsError(try provider.execute(
            request: JanusRequest(operation: JanusOperation.inputSend, params: ["target": enabledTarget.id, "action": "key", "keyCode": "36"]),
            target: enabledTarget,
            deadline: .now() + .seconds(2)
        )) { err in
            let capErr = err as? CapabilityError
            XCTAssertEqual(capErr?.error.code, .deadlineExceeded)
            XCTAssertEqual(capErr?.isHangFailure, true)
        }
    }
}
