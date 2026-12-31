import CryptoKit
import Foundation
import JanusProtocol
import JanusVMGuestCore
import XCTest

private final class MockVMGuestBackend: VMGuestBackend, @unchecked Sendable {
    private let lock = NSLock()
    var axTrusted = true
    var postEventAccess = false
    var cachedApps = 2
    var width = 1440
    var height = 900
    var lastAXDepth: Int?
    var lastAXNodes: Int?
    var lastIdentityBundle: String?
    var pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])

    func cachedAppCount() -> Int { lock.withLock { cachedApps } }
    func isAXTrusted() -> Bool { lock.withLock { axTrusted } }
    func hasPostEventAccess() -> Bool { lock.withLock { postEventAccess } }
    func displaySize() -> (width: Int, height: Int) { lock.withLock { (width, height) } }

    func identity(
        bundleId: String,
        expectedPID: Int32?,
        expectedBinaryPath: String?,
        expectedSHA256: String?
    ) -> [String: Any] {
        lock.withLock { lastIdentityBundle = bundleId }
        return [
            "ok": true,
            "protocolVersion": 3,
            "bundleIdentifier": bundleId,
            "pid": Int32(4242),
            "launchGeneration": "4242-1000",
            "executablePath": "/Applications/Fixture.app/Contents/MacOS/Fixture",
            "binarySHA256": expectedSHA256 ?? "deadbeef",
            "isFrontmost": true,
            "hasActiveSheet": false,
            "matchingPIDs": [Int32(4242)],
        ]
    }

    func axTree(bundleId: String, maxDepth: Int, maxNodes: Int) -> Result<VMGuestAXTreeOutput, VMGuestError> {
        lock.withLock {
            lastAXDepth = maxDepth
            lastAXNodes = maxNodes
        }
        let child = AXTreeNode(
            identifier: "toggle.sample",
            title: "Sample Toggle",
            role: "AXCheckBox",
            bounds: AXBounds(x: 16, y: 24, width: 120, height: 22),
            isEnabled: true,
            hasKeyboardFocus: false,
            toggleState: "on"
        )
        let tree = AXTreeNode(
            identifier: "win.main",
            title: "Mock Window",
            role: "AXWindow",
            bounds: AXBounds(x: 0, y: 0, width: 640, height: 480),
            isEnabled: true,
            hasKeyboardFocus: true,
            children: [child]
        )
        return .success(VMGuestAXTreeOutput(pid: 4242, tree: tree))
    }

    func capture(bundleId: String?) -> Result<VMGuestCaptureOutput, VMGuestError> {
        let data = lock.withLock { pngBytes }
        return .success(VMGuestCaptureOutput(pngData: data, width: 640, height: 480))
    }
}

final class JanusVMGuestContractTests: XCTestCase {
    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        return try XCTUnwrap(obj as? [String: Any])
    }

    private func encodeLine(_ dict: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: dict, options: [])
    }

    func testPingAndHealthProtocolV3Fields() throws {
        let backend = MockVMGuestBackend()
        let dispatcher = VMGuestDispatcher(
            backend: backend,
            defaultBundle: "com.lixiaolai.janus.test-target",
            startedAt: "2026-12-31T00:00:00Z"
        )

        let pingOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "ping",
        ]))
        XCTAssertFalse(pingOut.shouldStop)
        let pingJSON = try decodeJSON(pingOut.response)
        XCTAssertEqual(pingJSON["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(pingJSON["id"] as? Int, 1)
        let pingRes = try XCTUnwrap(pingJSON["result"] as? [String: Any])
        XCTAssertEqual(pingRes["ok"] as? Bool, true)
        XCTAssertEqual(pingRes["pong"] as? Bool, true)
        XCTAssertEqual(pingRes["protocolVersion"] as? Int, 3)
        XCTAssertEqual(pingRes["serveProtocol"] as? String, "json-rpc-2.0")
        XCTAssertEqual(pingRes["requestsServed"] as? Int, 1)
        XCTAssertEqual(pingRes["cachedApps"] as? Int, 2)
        XCTAssertEqual(pingRes["axTrusted"] as? Bool, true)
        XCTAssertEqual(pingRes["postEventAccess"] as? Bool, false)

        let healthOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "health",
        ]))
        XCTAssertFalse(healthOut.shouldStop)
        let healthJSON = try decodeJSON(healthOut.response)
        let healthRes = try XCTUnwrap(healthJSON["result"] as? [String: Any])
        XCTAssertEqual(healthRes["ok"] as? Bool, true)
        XCTAssertEqual(healthRes["agent"] as? String, "janus-vm-guest")
        XCTAssertEqual(healthRes["protocolVersion"] as? Int, 3)
        XCTAssertEqual(healthRes["serveProtocol"] as? String, "json-rpc-2.0")
        XCTAssertEqual(healthRes["startedAt"] as? String, "2026-12-31T00:00:00Z")
        XCTAssertEqual(healthRes["requestsServed"] as? Int, 2)
        XCTAssertEqual(healthRes["displayWidth"] as? Int, 1440)
        XCTAssertEqual(healthRes["displayHeight"] as? Int, 900)
        XCTAssertEqual(
            healthRes["capabilities"] as? [String],
            ["ping", "health", "capture", "ax-tree", "identity", "shutdown"]
        )
    }

    func testIdentityAXTreeCaptureAndShutdown() throws {
        let backend = MockVMGuestBackend()
        let dispatcher = VMGuestDispatcher(backend: backend)

        // identity missing bundleId -> -32602 INVALID_REQUEST
        let idErrOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 10,
            "method": "identity",
            "params": [:],
        ]))
        let idErr = try XCTUnwrap((try decodeJSON(idErrOut.response))["error"] as? [String: Any])
        XCTAssertEqual(idErr["code"] as? Int, -32602)
        XCTAssertEqual(idErr["errorCode"] as? String, "INVALID_REQUEST")

        // identity with bundleId — assert exact Protocol v3 GuestIdentityJSON keys
        let idOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 11,
            "method": "identity",
            "params": ["bundleId": "com.lixiaolai.janus.test-target", "expectedPid": 4242],
        ]))
        let idRes = try XCTUnwrap((try decodeJSON(idOut.response))["result"] as? [String: Any])
        XCTAssertEqual(idRes["ok"] as? Bool, true)
        XCTAssertEqual(idRes["protocolVersion"] as? Int, 3)
        XCTAssertEqual(idRes["bundleIdentifier"] as? String, "com.lixiaolai.janus.test-target")
        XCTAssertEqual(idRes["pid"] as? Int, 4242)
        XCTAssertEqual(idRes["launchGeneration"] as? String, "4242-1000")
        XCTAssertEqual(idRes["executablePath"] as? String, "/Applications/Fixture.app/Contents/MacOS/Fixture")
        XCTAssertEqual(idRes["binarySHA256"] as? String, "deadbeef")
        XCTAssertEqual(idRes["isFrontmost"] as? Bool, true)
        XCTAssertEqual(idRes["hasActiveSheet"] as? Bool, false)
        XCTAssertEqual(idRes["matchingPIDs"] as? [Int], [4242])
        XCTAssertEqual(backend.lastIdentityBundle, "com.lixiaolai.janus.test-target")

        // Strict Codable decode mirroring Faber Protocol v3 GuestIdentityEnvelope
        struct GuestIdentityEnvelope: Decodable {
            let ok: Bool
            let errorCode: String?
            let detail: String?
            let protocolVersion: Int
            let bundleIdentifier: String
            let pid: Int32
            let launchGeneration: String
            let executablePath: String
            let binarySHA256: String
            let isFrontmost: Bool
            let foregroundWindowTitle: String?
            let foregroundWindowOwnerPID: Int32?
            let foregroundWindowID: Int?
            let hasActiveSheet: Bool
            let sheetTitle: String?
            let sheetOwnerPID: Int32?
            let matchingPIDs: [Int32]
        }
        let idData = try JSONSerialization.data(withJSONObject: idRes, options: [])
        let decodedID = try JSONDecoder().decode(GuestIdentityEnvelope.self, from: idData)
        XCTAssertEqual(decodedID.bundleIdentifier, "com.lixiaolai.janus.test-target")
        XCTAssertEqual(decodedID.binarySHA256, "deadbeef")
        XCTAssertEqual(decodedID.matchingPIDs, [4242])

        // ax-tree clamps depth into 1...16, nodes into 1...128, and emits Protocol v3 LiveAXNode keys
        let axOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 12,
            "method": "ax-tree",
            "params": ["bundleId": "com.lixiaolai.janus.test-target", "maxDepth": 99, "maxNodes": 500],
        ]))
        let axRes = try XCTUnwrap((try decodeJSON(axOut.response))["result"] as? [String: Any])
        XCTAssertEqual(axRes["ok"] as? Bool, true)
        XCTAssertEqual(axRes["pid"] as? Int, 4242)
        XCTAssertEqual(backend.lastAXDepth, 16)
        XCTAssertEqual(backend.lastAXNodes, 128)
        let treeDict = try XCTUnwrap(axRes["tree"] as? [String: Any])
        XCTAssertEqual(treeDict["automationId"] as? String, "win.main")
        XCTAssertEqual(treeDict["name"] as? String, "Mock Window")
        XCTAssertEqual(treeDict["controlType"] as? String, "AXWindow")
        XCTAssertNil(treeDict["identifier"])
        XCTAssertNil(treeDict["role"])
        struct LiveAXBounds: Decodable { let x: Int; let y: Int; let width: Int; let height: Int }
        struct LiveAXNode: Decodable {
            let automationId: String
            let name: String
            let controlType: String
            let bounds: LiveAXBounds
            let isEnabled: Bool
            let hasKeyboardFocus: Bool
            let toggleState: String?
            let children: [LiveAXNode]
        }
        let treeData = try JSONSerialization.data(withJSONObject: treeDict, options: [])
        let decodedTree = try JSONDecoder().decode(LiveAXNode.self, from: treeData)
        XCTAssertEqual(decodedTree.automationId, "win.main")
        XCTAssertEqual(decodedTree.name, "Mock Window")
        XCTAssertEqual(decodedTree.controlType, "AXWindow")
        XCTAssertEqual(decodedTree.children.count, 1)
        XCTAssertEqual(decodedTree.children[0].automationId, "toggle.sample")
        XCTAssertEqual(decodedTree.children[0].name, "Sample Toggle")
        XCTAssertEqual(decodedTree.children[0].controlType, "AXCheckBox")
        XCTAssertEqual(decodedTree.children[0].toggleState, "on")

        // ax-tree with ungranted AX -> -32004 HELPER_UNAVAILABLE
        backend.axTrusted = false
        let axDeniedOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 13,
            "method": "ax-tree",
            "params": ["bundleId": "com.lixiaolai.janus.test-target"],
        ]))
        let axDeniedErr = try XCTUnwrap((try decodeJSON(axDeniedOut.response))["error"] as? [String: Any])
        XCTAssertEqual(axDeniedErr["code"] as? Int, -32004)
        XCTAssertEqual(axDeniedErr["errorCode"] as? String, "HELPER_UNAVAILABLE")

        // capture inline base64
        let expectedDigest = SHA256.hash(data: backend.pngBytes).map { String(format: "%02x", $0) }.joined()
        let capOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 14,
            "method": "capture",
            "params": ["bundleId": "com.lixiaolai.janus.test-target", "output": "-"],
        ]))
        let capRes = try XCTUnwrap((try decodeJSON(capOut.response))["result"] as? [String: Any])
        XCTAssertEqual(capRes["ok"] as? Bool, true)
        XCTAssertEqual(capRes["format"] as? String, "png")
        XCTAssertEqual(capRes["sha256"] as? String, expectedDigest)
        XCTAssertEqual(capRes["base64"] as? String, backend.pngBytes.base64EncodedString())

        // capture atomic file output
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vg-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let outFile = tempDir.appendingPathComponent("shot.png").path
        let capFileOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 15,
            "method": "capture",
            "params": ["bundleId": "com.lixiaolai.janus.test-target", "output": outFile],
        ]))
        let capFileRes = try XCTUnwrap((try decodeJSON(capFileOut.response))["result"] as? [String: Any])
        XCTAssertEqual(capFileRes["ok"] as? Bool, true)
        XCTAssertEqual(capFileRes["outputPath"] as? String, outFile)
        XCTAssertEqual(capFileRes["sha256"] as? String, expectedDigest)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outFile)), backend.pngBytes)

        // shutdown returns shouldStop = true
        let stopOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 16,
            "method": "shutdown",
        ]))
        XCTAssertTrue(stopOut.shouldStop)
        let stopRes = try XCTUnwrap((try decodeJSON(stopOut.response))["result"] as? [String: Any])
        XCTAssertEqual(stopRes["ok"] as? Bool, true)
        XCTAssertEqual(stopRes["shuttingDown"] as? Bool, true)
    }

    func testFramingAndErrorCodes() throws {
        let dispatcher = VMGuestDispatcher(backend: MockVMGuestBackend())

        // Invalid JSON -> -32700 PROTOCOL_ERROR
        let parseOut = dispatcher.dispatch(line: Data("{not-json".utf8))
        let parseErr = try XCTUnwrap((try decodeJSON(parseOut.response))["error"] as? [String: Any])
        XCTAssertEqual(parseErr["code"] as? Int, -32700)
        XCTAssertEqual(parseErr["errorCode"] as? String, "PROTOCOL_ERROR")

        // Missing method -> -32600 PROTOCOL_ERROR
        let missingOut = dispatcher.dispatch(line: try encodeLine(["jsonrpc": "2.0", "id": 3]))
        let missingErr = try XCTUnwrap((try decodeJSON(missingOut.response))["error"] as? [String: Any])
        XCTAssertEqual(missingErr["code"] as? Int, -32600)
        XCTAssertEqual(missingErr["errorCode"] as? String, "PROTOCOL_ERROR")

        // Unknown method -> -32601 PROTOCOL_ERROR
        let unknownOut = dispatcher.dispatch(line: try encodeLine(["jsonrpc": "2.0", "id": 4, "method": "nope"]))
        let unknownErr = try XCTUnwrap((try decodeJSON(unknownOut.response))["error"] as? [String: Any])
        XCTAssertEqual(unknownErr["code"] as? Int, -32601)
        XCTAssertEqual(unknownErr["errorCode"] as? String, "PROTOCOL_ERROR")

        // Invalid boolean param for maxDepth -> -32602 INVALID_REQUEST
        let badDepthOut = dispatcher.dispatch(line: try encodeLine([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "ax-tree",
            "params": ["bundleId": "com.example.fixture", "maxDepth": true],
        ]))
        let badDepthErr = try XCTUnwrap((try decodeJSON(badDepthOut.response))["error"] as? [String: Any])
        XCTAssertEqual(badDepthErr["code"] as? Int, -32602)
        XCTAssertEqual(badDepthErr["errorCode"] as? String, "INVALID_REQUEST")

        // Oversized frame > 16 MiB -> -32600 PROTOCOL_ERROR
        let huge = Data(repeating: 0x41, count: VMGuestDispatcher.maxFrameBytes + 1)
        let hugeOut = dispatcher.dispatch(line: huge)
        let hugeErr = try XCTUnwrap((try decodeJSON(hugeOut.response))["error"] as? [String: Any])
        XCTAssertEqual(hugeErr["code"] as? Int, -32600)
        XCTAssertEqual(hugeErr["errorCode"] as? String, "PROTOCOL_ERROR")
    }
}
