import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport
import XCTest

private struct MCPTestAuth: PeerAuthenticator {
    func authenticate(socketFD: Int32) throws -> PeerIdentity {
        PeerIdentity(
            uid: getuid(),
            pid: getpid(),
            pidVersion: 1,
            bundleIdentifier: "com.example.janus-mcp",
            teamIdentifier: nil,
            requirementMatched: true
        )
    }
}

private final class MCPStubTitleProvider: CapabilityProvider {
    let descriptor = CapabilityDescriptor(
        name: JanusOperation.testWindowTitle,
        requiredService: "Accessibility",
        readOnly: true,
        maxDeadlineMs: 5000
    )

    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: .granted, service: "Accessibility")
    }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        CapabilityExecutionResult(payload: .windowTitle(WindowTitleResult(
            targetId: target.id,
            pid: 4321,
            launchGeneration: "4321-1",
            title: "MCP Live Window",
            hasActiveSheet: false
        )))
    }
}

final class JanusMCPTests: XCTestCase {
    func testMCPStdioParityAgainstRealHostServer() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("m.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: AllowlistConfig(
                policyVersion: "v1-mcp",
                targets: [AllowlistTarget(
                    id: "fixture-app",
                    bundleIdentifier: "com.example.JanusTestTarget",
                    allowedOperations: [JanusOperation.testWindowTitle]
                )]
            ),
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [MCPStubTitleProvider()]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let mcpBinary = try locateMCPBinary()
        let lines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"test_window.title","arguments":{"target":"fixture-app"}}}"#,
                #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"test_window.title","arguments":{"target":"not-allowed"}}}"#,
            ]
        )

        // Notification produces no output, so 5 responses expected.
        XCTAssertEqual(lines.count, 5)
        let byID = Dictionary(uniqueKeysWithValues: lines.compactMap { obj -> (Int, [String: Any])? in
            guard let id = obj["id"] as? Int else { return nil }
            return (id, obj)
        })

        // 1. initialize
        let initResult = byID[1]?["result"] as? [String: Any]
        XCTAssertEqual(initResult?["protocolVersion"] as? String, "2025-11-25")
        let serverInfo = initResult?["serverInfo"] as? [String: Any]
        XCTAssertEqual(serverInfo?["version"] as? String, JanusVersion.current)

        // 2. ping
        XCTAssertNotNil(byID[2]?["result"])

        // 3. tools/list dynamically matches host capabilities + control verbs
        let tools = ((byID[3]?["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let toolNames = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(toolNames.contains("health"))
        XCTAssertTrue(toolNames.contains("capabilities.list"))
        XCTAssertTrue(toolNames.contains("test_window.title"))

        // 4. tools/call success -> isError false + structuredContent
        let okResult = byID[4]?["result"] as? [String: Any]
        XCTAssertEqual(okResult?["isError"] as? Bool, false)
        let okStructured = okResult?["structuredContent"] as? [String: Any]
        XCTAssertEqual(okStructured?["ok"] as? Bool, true)
        XCTAssertEqual(okStructured?["policyVersion"] as? String, "v1-mcp")
        let contentArr = okResult?["content"] as? [[String: Any]]
        XCTAssertEqual(contentArr?.first?["type"] as? String, "text")

        // 5. tools/call policy denied -> isError true + structuredContent POLICY_DENIED
        let errResult = byID[5]?["result"] as? [String: Any]
        XCTAssertEqual(errResult?["isError"] as? Bool, true)
        let errStructured = errResult?["structuredContent"] as? [String: Any]
        let errObj = errStructured?["error"] as? [String: Any]
        XCTAssertEqual(errObj?["code"] as? String, "POLICY_DENIED")
    }

    func testMCPOfflineHostFailsClosed() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mcpBinary = try locateMCPBinary()
        let lines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: dir.appendingPathComponent("missing.sock").path,
            requests: [
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"health","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
            ]
        )
        XCTAssertEqual(lines.count, 2)
        let result = lines[0]["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
        let structured = result?["structuredContent"] as? [String: Any]
        let err = structured?["error"] as? [String: Any]
        XCTAssertEqual(err?["code"] as? String, "HOST_UNAVAILABLE")

        let tools = ((lines[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, Set([
            "health",
            "capabilities.list",
            "test_window.title",
            "ax.tree",
            "capture",
            "apple_events.query",
            "workspace.read",
            "workspace.write",
            "input.send",
        ]))
    }

    func testMCPValidationRejectsMalformedRequestsAndHelpExits() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mcpBinary = try locateMCPBinary()
        let missingSocket = dir.appendingPathComponent("missing.sock").path

        // --help must exit 0 without blocking on stdin.
        let helpProc = Process()
        helpProc.executableURL = mcpBinary
        helpProc.arguments = ["--help"]
        let helpOut = Pipe()
        helpProc.standardInput = Pipe() // Intentionally left open to prove non-blocking exit.
        helpProc.standardOutput = helpOut
        try helpProc.run()
        let helpDeadline = Date().addingTimeInterval(2.0)
        while helpProc.isRunning && Date() < helpDeadline {
            usleep(10_000)
        }
        XCTAssertFalse(helpProc.isRunning, "janus-mcp --help blocked on stdin")
        XCTAssertEqual(helpProc.terminationStatus, 0)
        let helpText = String(decoding: helpOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(helpText.contains("Usage: janus-mcp"))

        let oversized = "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"ping\",\"pad\":\""
            + String(repeating: "a", count: JanusProtocolConstants.maxFrameBytes + 64)
            + "\"}"

        let lines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: missingSocket,
            requests: [
                #"{"jsonrpc":"1.0","id":1,"method":"ping"}"#,
                #"{"id":2,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":[]}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nonexistent_tool","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"health","arguments":{"extra":1}}}"#,
                #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"ax.tree","arguments":{"target":"fixture-app","maxDepth":true}}}"#,
                #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"ax.tree","arguments":{"target":"fixture-app","maxNodes":true}}}"#,
                #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"ax.tree","arguments":{"target":"fixture-app","expectedGeneration":true}}}"#,
                #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"input.send","arguments":{"target":"fixture-app","action":"click","x":true,"y":10}}}"#,
                #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"input.send","arguments":{"target":"fixture-app","action":"key","keyCode":true}}}"#,
                oversized,
                #"{"jsonrpc":"2.0","id":9,"method":"ping"}"#,
            ]
        )

        XCTAssertEqual(lines.count, 13)

        // 0: jsonrpc "1.0" -> -32600
        XCTAssertEqual((lines[0]["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertEqual(lines[0]["id"] as? Int, 1)

        // 1: missing jsonrpc -> -32600
        XCTAssertEqual((lines[1]["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertEqual(lines[1]["id"] as? Int, 2)

        // 2: boolean id -> -32600 with id: null (never echo true)
        XCTAssertEqual((lines[2]["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertTrue(lines[2]["id"] is NSNull)

        // 3: non-object params -> -32602
        XCTAssertEqual((lines[3]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[3]["id"] as? Int, 3)

        // 4: unknown tool -> local -32602 (never forwarded to socket as HOST_UNAVAILABLE)
        XCTAssertNil(lines[4]["result"])
        XCTAssertEqual((lines[4]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[4]["id"] as? Int, 4)

        // 5: unknown argument key -> -32602
        XCTAssertEqual((lines[5]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[5]["id"] as? Int, 5)

        // 6: maxDepth: true -> -32602
        XCTAssertEqual((lines[6]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[6]["id"] as? Int, 6)

        // 7: maxNodes: true -> -32602
        XCTAssertEqual((lines[7]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[7]["id"] as? Int, 7)

        // 8: expectedGeneration: true -> -32602
        XCTAssertEqual((lines[8]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[8]["id"] as? Int, 8)

        // 9: x: true -> -32602
        XCTAssertEqual((lines[9]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[9]["id"] as? Int, 10)

        // 10: keyCode: true -> -32602
        XCTAssertEqual((lines[10]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(lines[10]["id"] as? Int, 11)

        // 11: oversized line (> 1 MiB) -> -32600
        XCTAssertEqual((lines[11]["error"] as? [String: Any])?["code"] as? Int, -32600)
        XCTAssertTrue(lines[11]["id"] is NSNull)

        // 12: resyncs cleanly and serves subsequent ping
        XCTAssertEqual(lines[12]["id"] as? Int, 9)
        XCTAssertNotNil(lines[12]["result"])
    }

    private func locateMCPBinary() throws -> URL {
        // SwiftPM places built executables alongside the `.xctest` bundle.
        let bundleURL = Bundle(for: type(of: self)).bundleURL
        let sibling = bundleURL.deletingLastPathComponent().appendingPathComponent("janus-mcp")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debugBin = repoRoot.appendingPathComponent(".build/debug/janus-mcp")
        if FileManager.default.isExecutableFile(atPath: debugBin.path) {
            return debugBin
        }
        throw NSError(domain: "JanusMCPTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "janus-mcp binary not found"])
    }

    private func runMCPSession(binaryURL: URL, socketPath: String, requests: [String]) throws -> [[String: Any]] {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = ["--socket", socketPath]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        let payload = requests.joined(separator: "\n") + "\n"
        stdinPipe.fileHandleForWriting.write(Data(payload.utf8))
        stdinPipe.fileHandleForWriting.closeFile()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")

        let text = String(decoding: outData, as: UTF8.self)
        return try text
            .split(separator: "\n")
            .map { line in
                guard let data = String(line).data(using: .utf8),
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw NSError(domain: "JanusMCPTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON line: \(line)"])
                }
                return obj
            }
    }
}
