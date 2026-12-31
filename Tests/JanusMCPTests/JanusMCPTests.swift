import CryptoKit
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

private final class MCPStubCaptureProvider: CapabilityProvider {
    let descriptor = CapabilityDescriptor(
        name: JanusOperation.capture,
        requiredService: "ScreenCapture",
        readOnly: true,
        maxDeadlineMs: 5000
    )

    let bytesProvider: @Sendable () throws -> (data: Data, fd: Int32)

    init(bytesProvider: @escaping @Sendable () throws -> (data: Data, fd: Int32)) {
        self.bytesProvider = bytesProvider
    }

    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: .granted, service: "ScreenCapture")
    }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        let provided = try bytesProvider()
        let sha = SHA256.hash(data: provided.data).map { String(format: "%02x", $0) }.joined()
        return CapabilityExecutionResult(
            payload: .capture(CaptureResult(
                targetId: target.id,
                mimeType: "image/png",
                width: 2,
                height: 2,
                byteCount: provided.data.count,
                hasFD: true,
                sha256: sha
            )),
            attachedFD: provided.fd
        )
    }
}

private final class MCPStubGenericProvider: CapabilityProvider {
    let descriptor: CapabilityDescriptor
    let handler: @Sendable (JanusRequest, AllowlistTarget) throws -> JanusPayload

    init(
        descriptor: CapabilityDescriptor,
        handler: @escaping @Sendable (JanusRequest, AllowlistTarget) throws -> JanusPayload
    ) {
        self.descriptor = descriptor
        self.handler = handler
    }

    func preflight() -> CapabilityPreflight {
        CapabilityPreflight(state: .granted, service: descriptor.requiredService)
    }

    func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        CapabilityExecutionResult(payload: try handler(request, target))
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

        let mcpBinary = try locateBinary(named: "janus-mcp")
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

        // 3. tools/list dynamically matches host capabilities + control verbs + hostOnline: true
        let listResult = byID[3]?["result"] as? [String: Any]
        XCTAssertEqual(listResult?["hostOnline"] as? Bool, true)
        let tools = (listResult?["tools"] as? [[String: Any]]) ?? []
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

    func testMCPOfflineHostFailsClosedAndExposesFullParityTools() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mcpBinary = try locateBinary(named: "janus-mcp")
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

        let listResult = lines[1]["result"] as? [String: Any]
        XCTAssertEqual(listResult?["hostOnline"] as? Bool, false)
        let tools = (listResult?["tools"] as? [[String: Any]]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, Set([
            "health",
            "capabilities.list",
            "test_window.title",
            "ax.tree",
            "windows.list",
            "capture",
            "apple_events.query",
            "workspace.read",
            "workspace.write",
            "workspace.list",
            "workspace.stat",
            "input.send",
            "tcc.inspect",
            "tcc.orphans",
            "tcc.reset",
            "elevation.grant",
            "elevation.status",
            "elevation.revoke",
        ]))

        // Verify input.send schema exposes scroll + named key + target discovery guidance.
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool -> (String, [String: Any])? in
            guard let name = tool["name"] as? String else { return nil }
            return (name, tool)
        })
        let inputSchema = (byName["input.send"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: Any]
        XCTAssertNotNil(inputSchema?["deltaX"])
        XCTAssertNotNil(inputSchema?["deltaY"])
        XCTAssertNotNil(inputSchema?["key"])
        let actions = (inputSchema?["action"] as? [String: Any])?["enum"] as? [String]
        XCTAssertEqual(actions, ["click", "scroll", "key", "text"])
        let targetDesc = ((inputSchema?["target"] as? [String: Any])?["description"] as? String) ?? ""
        XCTAssertTrue(targetDesc.contains("health"))
        XCTAssertTrue(targetDesc.contains("targetIds"))
        XCTAssertEqual((byName["input.send"]?["_meta"] as? [String: Any])?["hostOnline"] as? Bool, false)

        // Verify host-scoped Wave 1 tools do not require target and expose exact Wave 1 fields.
        for hostTool in ["tcc.inspect", "tcc.orphans", "tcc.reset", "elevation.grant", "elevation.status", "elevation.revoke"] {
            let schema = byName[hostTool]?["inputSchema"] as? [String: Any]
            let props = schema?["properties"] as? [String: Any]
            let req = (schema?["required"] as? [String]) ?? []
            XCTAssertNil(props?["target"], "\(hostTool) must not expose target property")
            XCTAssertFalse(req.contains("target"), "\(hostTool) must not require target")
        }
        let tccResetReq = Set(((byName["tcc.reset"]?["inputSchema"] as? [String: Any])?["required"] as? [String]) ?? [])
        XCTAssertEqual(tccResetReq, Set(["service", "bundleId"]))
        let grantReq = Set(((byName["elevation.grant"]?["inputSchema"] as? [String: Any])?["required"] as? [String]) ?? [])
        XCTAssertEqual(grantReq, Set(["totp"]))
    }

    func testMCPCaptureReturnsBase64ImageBlockAndRejectsOversized8MiB() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jmc-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("c.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        // Minimal valid PNG header + IEND chunk bytes sent through a real POSIX pipe FD.
        let samplePNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82,
        ])

        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var oversized = false
            func setOversized(_ val: Bool) { lock.withLock { oversized = val } }
            func isOversized() -> Bool { lock.withLock { oversized } }
        }
        let modeBox = ModeBox()

        let captureProvider = MCPStubCaptureProvider {
            if modeBox.isOversized() {
                let big = Data(repeating: 0x41, count: 8 * 1024 * 1024 + 1)
                let fd = try SocketFDTransfer.createAnonymousFD(with: big)
                return (big, fd)
            }
            var pipeFDs: [Int32] = [-1, -1]
            guard pipe(&pipeFDs) == 0 else {
                throw CapabilityError(code: .internalError, detailCode: "pipe_failed")
            }
            let readFD = pipeFDs[0]
            let writeFD = pipeFDs[1]
            try samplePNG.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = write(writeFD, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CapabilityError(code: .internalError, detailCode: "pipe_write_failed")
                    }
                    written += n
                }
            }
            close(writeFD)
            return (samplePNG, readFD)
        }

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: AllowlistConfig(
                policyVersion: "v1-cap",
                targets: [AllowlistTarget(
                    id: "fixture-app",
                    bundleIdentifier: "com.example.JanusTestTarget",
                    allowedOperations: [JanusOperation.capture]
                )]
            ),
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [captureProvider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let mcpBinary = try locateBinary(named: "janus-mcp")

        // 1. Valid PNG delivered via pipe FD -> MCP image content block with exact decoded bytes.
        let okLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"capture","arguments":{"target":"fixture-app"}}}"#,
            ]
        )
        XCTAssertEqual(okLines.count, 1)
        let okRes = okLines[0]["result"] as? [String: Any]
        XCTAssertEqual(okRes?["isError"] as? Bool, false)
        let content = (okRes?["content"] as? [[String: Any]]) ?? []
        let imageBlock = content.first(where: { ($0["type"] as? String) == "image" })
        XCTAssertNotNil(imageBlock)
        XCTAssertEqual(imageBlock?["mimeType"] as? String, "image/png")
        let decodedData = (imageBlock?["data"] as? String).flatMap { Data(base64Encoded: $0) }
        XCTAssertEqual(decodedData, samplePNG)
        let textBlock = content.first(where: { ($0["type"] as? String) == "text" })
        XCTAssertNotNil(textBlock)

        // 2. Oversized > 8 MiB payload -> explicit structured error, no image block.
        modeBox.setOversized(true)
        let errLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"capture","arguments":{"target":"fixture-app"}}}"#,
            ]
        )
        XCTAssertEqual(errLines.count, 1)
        let errRes = errLines[0]["result"] as? [String: Any]
        XCTAssertEqual(errRes?["isError"] as? Bool, true)
        let errContent = (errRes?["content"] as? [[String: Any]]) ?? []
        XCTAssertNil(errContent.first(where: { ($0["type"] as? String) == "image" }))
        let errDetail = ((errRes?["structuredContent"] as? [String: Any])?["error"] as? [String: Any])?["detailCode"] as? String
        XCTAssertEqual(errDetail, "fd_payload_too_large")
    }

    func testMCPAttributionTokenEnvAndWave1ToolCallsAndProbeTimeoutCap() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jma-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mcpBinary = try locateBinary(named: "janus-mcp")
        let socketPath = dir.appendingPathComponent("a.sock").path

        // 1. Missing attribution env var fails closed immediately.
        let missingProc = Process()
        missingProc.executableURL = mcpBinary
        missingProc.arguments = ["--socket", socketPath, "--attribution-token-env", "JANUS_NONEXISTENT_TOKEN_VAR"]
        let missingErr = Pipe()
        missingProc.standardInput = Pipe()
        missingProc.standardError = missingErr
        try missingProc.run()
        missingProc.waitUntilExit()
        XCTAssertEqual(missingProc.terminationStatus, JanusErrorCode.invalidRequest.cliExitCode)

        // 2. Attribution token passes + Wave 1 tools (windows.list, workspace.list, workspace.stat, input.send scroll/key).
        let rawToken = "mcp-test-attribution-secret-9911"
        let tokenHash = AttributionTokenStore.sha256Hex(of: rawToken)
        let auditPath = dir.appendingPathComponent("audit.log").path

        let winProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.windowsList, requiredService: "ScreenCapture", readOnly: true, maxDeadlineMs: 5000)
        ) { _, target in
            .windowsList(WindowsListResult(
                targetId: target.id,
                pid: 77,
                launchGeneration: "77-1",
                windows: [WindowListEntry(windowId: 10, title: "Main", bounds: AXBounds(x: 0, y: 0, width: 400, height: 300), isOnScreen: true)]
            ))
        }
        let wsListProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.workspaceList, requiredService: nil, readOnly: true, maxDeadlineMs: 5000)
        ) { _, target in
            .workspaceList(WorkspaceListResult(
                targetId: target.id,
                relativePath: ".",
                entries: [WorkspaceListEntry(name: "hello.txt", isDirectory: false, isSymlink: false, size: 5)],
                truncated: false
            ))
        }
        let wsStatProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.workspaceStat, requiredService: nil, readOnly: true, maxDeadlineMs: 5000)
        ) { req, target in
            .workspaceStat(WorkspaceStatResult(
                targetId: target.id,
                relativePath: req.params?["path"] ?? "",
                size: 5,
                sha256: String(repeating: "a", count: 64),
                isRegularFile: true,
                mtime: 100.0
            ))
        }
        let inputProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.inputSend, requiredService: "PostEvent", readOnly: false, maxDeadlineMs: 2000)
        ) { req, target in
            let action = req.params?["action"] ?? ""
            if action == "scroll" {
                XCTAssertEqual(req.params?["deltaX"], "-10")
                XCTAssertEqual(req.params?["deltaY"], "40")
            } else if action == "key" {
                XCTAssertEqual(req.params?["key"], "return")
            }
            return .inputSend(InputSendResult(targetId: target.id, action: action, eventsSent: 1))
        }

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: AllowlistConfig(
                policyVersion: "v1-w1",
                targets: [AllowlistTarget(
                    id: "fixture-app",
                    bundleIdentifier: "com.example.JanusTestTarget",
                    allowedOperations: [
                        JanusOperation.windowsList,
                        JanusOperation.workspaceList,
                        JanusOperation.workspaceStat,
                        JanusOperation.inputSend,
                    ]
                )],
                attributionTokens: [AttributionTokenEntry(tokenId: "mcp-agent", sha256: tokenHash, label: "MCP Agent")]
            ),
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [winProvider, wsListProvider, wsStatProvider, inputProvider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()

        let w1Lines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            extraArgs: ["--attribution-token-env", "JANUS_TEST_MCP_TOK"],
            environment: ["JANUS_TEST_MCP_TOK": rawToken],
            requests: [
                #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"windows.list","arguments":{"target":"fixture-app"}}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"workspace.list","arguments":{"target":"fixture-app"}}}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"workspace.stat","arguments":{"target":"fixture-app","path":"hello.txt"}}}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"input.send","arguments":{"target":"fixture-app","action":"scroll","deltaX":-10,"deltaY":40}}}"#,
                #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"input.send","arguments":{"target":"fixture-app","action":"key","key":"return"}}}"#,
            ]
        )
        runtime.stop()
        XCTAssertEqual(w1Lines.count, 5)
        for line in w1Lines {
            XCTAssertEqual((line["result"] as? [String: Any])?["isError"] as? Bool, false)
        }
        let auditText = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertTrue(auditText.contains("mcp-agent"))
        XCTAssertFalse(auditText.contains(rawToken))

        // 3. Stalled host socket on tools/list caps probe at 1500 ms (never stalls 5s).
        let stalledSocketPath = dir.appendingPathComponent("stall.sock").path
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { close(listenFD) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { buf in
                _ = strlcpy(buf, stalledSocketPath, 104)
            }
        }
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(listen(listenFD, 4), 0)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let stallLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: stalledSocketPath,
            extraArgs: ["--timeout-ms", "5000"],
            requests: [#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#]
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(elapsedMs, 3_500.0, "tools/list probe exceeded 1500 ms cap (elapsed \(elapsedMs) ms)")
        XCTAssertEqual((stallLines.first?["result"] as? [String: Any])?["hostOnline"] as? Bool, false)
    }

    func testMCPValidationRejectsMalformedRequestsAndHelpExits() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jm-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mcpBinary = try locateBinary(named: "janus-mcp")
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
        XCTAssertTrue(helpText.contains("--attribution-token-env"))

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

    func testCLICaptureAtomicSaveWarningHelpAllowlistAndDoctor() throws {
        let cliBinary = try locateBinary(named: "janus")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jcli-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. --help / -h on top-level and all subcommands exit 0
        for helpArgs in [
            ["--help"],
            ["-h"],
            ["version", "--help"],
            ["health", "-h"],
            ["capabilities", "--help"],
            ["call", "--help"],
            ["allowlist", "--help"],
            ["allowlist", "init", "-h"],
            ["allowlist", "add", "--help"],
            ["allowlist", "check", "-h"],
            ["doctor", "--help"],
        ] {
            let res = try runCLI(binaryURL: cliBinary, arguments: helpArgs)
            XCTAssertEqual(res.status, 0, "Expected exit 0 for \(helpArgs)")
            XCTAssertTrue(res.stdout.contains("Usage:"), "Missing Usage for \(helpArgs)")
        }

        // 2. allowlist init -> add -> check lifecycle
        let allowlistPath = dir.appendingPathComponent("allowlist.json").path
        let initRes = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "init", "--path", allowlistPath])
        XCTAssertEqual(initRes.status, 0)
        let initJSON = try parseJSONObject(initRes.stdout)
        XCTAssertEqual(initJSON["ok"] as? Bool, true)
        XCTAssertEqual(initJSON["mode"] as? String, "0600")
        XCTAssertEqual(initJSON["targetCount"] as? Int, 0)

        // Second init without --force fails
        let initDup = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "init", "--path", allowlistPath])
        XCTAssertNotEqual(initDup.status, 0)

        // Add target
        let wsDir = dir.appendingPathComponent("ws").path
        let addRes = try runCLI(binaryURL: cliBinary, arguments: [
            "allowlist", "add",
            "--path", allowlistPath,
            "--id", "fixture-app",
            "--bundle", "com.lixiaolai.janus.test-target",
            "--ops", "test_window.title,capture,workspace.read",
            "--workspace-root", wsDir,
            "--allow-synthetic-input",
        ])
        XCTAssertEqual(addRes.status, 0, addRes.stdout + addRes.stderr)
        let addJSON = try parseJSONObject(addRes.stdout)
        XCTAssertEqual(addJSON["ok"] as? Bool, true)
        XCTAssertEqual(addJSON["targetCount"] as? Int, 1)

        // Check valid 0600 allowlist
        let checkOK = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "check", "--path", allowlistPath])
        XCTAssertEqual(checkOK.status, 0)
        let checkJSON = try parseJSONObject(checkOK.stdout)
        XCTAssertEqual(checkJSON["ok"] as? Bool, true)
        XCTAssertEqual(checkJSON["mode"] as? String, "0600")
        XCTAssertEqual(checkJSON["targetCount"] as? Int, 1)

        // Bad permissions (0644) -> check fails + doctor reports chmod remediation
        chmod(allowlistPath, 0o644)
        let checkBadMode = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "check", "--path", allowlistPath])
        XCTAssertNotEqual(checkBadMode.status, 0)
        let badModeJSON = try parseJSONObject(checkBadMode.stdout)
        XCTAssertEqual(badModeJSON["ok"] as? Bool, false)
        XCTAssertEqual(badModeJSON["mode"] as? String, "0644")

        chmod(allowlistPath, 0o600)

        // Symlink allowlist rejected even with --force
        let symlinkAllowlist = dir.appendingPathComponent("sym-allowlist.json").path
        XCTAssertEqual(symlink(allowlistPath, symlinkAllowlist), 0)
        let symInit = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "init", "--path", symlinkAllowlist, "--force"])
        XCTAssertNotEqual(symInit.status, 0)
        let symCheck = try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "check", "--path", symlinkAllowlist])
        XCTAssertNotEqual(symCheck.status, 0)
        let symCheckJSON = try parseJSONObject(symCheck.stdout)
        XCTAssertEqual(symCheckJSON["isSymlink"] as? Bool, true)

        // 3. Live host: doctor + capture (--out & warning) + symlink rejection
        let socketPath = dir.appendingPathComponent("cli.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path
        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])

        final class CLIModeBox: @unchecked Sendable {
            private let lock = NSLock()
            var oversized = false
            func setOversized(_ val: Bool) { lock.withLock { oversized = val } }
            func isOversized() -> Bool { lock.withLock { oversized } }
        }
        let cliModeBox = CLIModeBox()

        let captureProvider = MCPStubCaptureProvider {
            let payload = cliModeBox.isOversized() ? Data(repeating: 0x5A, count: 16 * 1024 * 1024 + 1) : samplePNG
            let fd = try SocketFDTransfer.createAnonymousFD(with: payload)
            return (payload, fd)
        }
        let loadedAllowlist = try AllowlistLoader.load(from: allowlistPath)
        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: loadedAllowlist,
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [captureProvider]),
            sessionProvider: StaticSessionStateProvider(.unlockedAqua)
        )
        try runtime.start()
        defer { runtime.stop() }

        let doctorOK = try runCLI(binaryURL: cliBinary, arguments: [
            "doctor", "--socket", socketPath, "--allowlist", allowlistPath,
        ])
        XCTAssertEqual(doctorOK.status, 0, doctorOK.stdout)
        let doctorJSON = try parseJSONObject(doctorOK.stdout)
        XCTAssertEqual(doctorJSON["ok"] as? Bool, true)
        XCTAssertEqual(doctorJSON["socketConnected"] as? Bool, true)
        XCTAssertEqual(doctorJSON["targetIds"] as? [String], ["fixture-app"])

        // Offline doctor reports remediation hints
        let doctorOffline = try runCLI(binaryURL: cliBinary, arguments: [
            "doctor", "--socket", dir.appendingPathComponent("missing.sock").path, "--allowlist", dir.appendingPathComponent("missing-allow.json").path,
        ])
        XCTAssertNotEqual(doctorOffline.status, 0)
        let doctorOfflineJSON = try parseJSONObject(doctorOffline.stdout)
        XCTAssertEqual(doctorOfflineJSON["ok"] as? Bool, false)
        let hints = (doctorOfflineJSON["remediation"] as? [String]) ?? []
        XCTAssertGreaterThanOrEqual(hints.count, 2)

        // capture without --out emits warning
        let capWarn = try runCLI(binaryURL: cliBinary, arguments: [
            "call", "capture", "--socket", socketPath, "--target", "fixture-app",
        ])
        XCTAssertEqual(capWarn.status, 0)
        let capWarnJSON = try parseJSONObject(capWarn.stdout)
        XCTAssertEqual(capWarnJSON["ok"] as? Bool, true)
        XCTAssertEqual(capWarnJSON["warning"] as? String, "pass --out <path> to save captured PNG")

        // capture with --out writes atomic 0600 PNG + returns savedPath, bytes, sha256
        let outPNG = dir.appendingPathComponent("shot.png").path
        let capOut = try runCLI(binaryURL: cliBinary, arguments: [
            "call", "capture", "--socket", socketPath, "--target", "fixture-app", "--out", outPNG,
        ])
        XCTAssertEqual(capOut.status, 0, capOut.stdout)
        let capOutJSON = try parseJSONObject(capOut.stdout)
        XCTAssertEqual(capOutJSON["ok"] as? Bool, true)
        XCTAssertEqual(capOutJSON["savedPath"] as? String, outPNG)
        XCTAssertEqual(capOutJSON["bytes"] as? Int, samplePNG.count)
        let expectedSHA = SHA256.hash(data: samplePNG).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(capOutJSON["sha256"] as? String, expectedSHA)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outPNG)), samplePNG)
        var outStat = stat()
        XCTAssertEqual(lstat(outPNG, &outStat), 0)
        XCTAssertEqual(outStat.st_mode & 0o777, 0o600)

        // capture --out refuses symlink target
        let symPNG = dir.appendingPathComponent("sym-shot.png").path
        XCTAssertEqual(symlink(outPNG, symPNG), 0)
        let capSym = try runCLI(binaryURL: cliBinary, arguments: [
            "call", "capture", "--socket", socketPath, "--target", "fixture-app", "--out", symPNG,
        ])
        XCTAssertNotEqual(capSym.status, 0)

        // capture --out rejects > 16 MiB payload
        cliModeBox.setOversized(true)
        let bigOutPNG = dir.appendingPathComponent("big.png").path
        let capBig = try runCLI(binaryURL: cliBinary, arguments: [
            "call", "capture", "--socket", socketPath, "--target", "fixture-app", "--out", bigOutPNG,
        ])
        XCTAssertNotEqual(capBig.status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bigOutPNG))
    }

    func testMCPHostScopedTCCAndElevationParityAndTOTPRedaction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jmtcc-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("t.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            var date = Date(timeIntervalSince1970: 1_700_000_000)
            func now() -> Date { lock.withLock { date } }
            func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
        }
        let clock = ClockBox()
        let seedStore = InMemoryTOTPSeedStore()
        let verifier = TOTPVerifier(clock: { clock.now() })
        let leaseStore = ElevationLeaseStore(clock: { clock.now() })

        let inspectProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccInspect, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: 5_000)
        ) { _, _ in
            .tccInspect(TCCInspectResult(
                fdaGranted: true,
                databasesRead: ["user"],
                skippedDatabases: [],
                totalEntries: 2,
                entries: [
                    TCCEntry(scope: "user", service: "kTCCServiceAccessibility", client: "com.example.Active", clientType: 0, authValue: 2, classification: "active", reason: "ok", resetSupported: true),
                    TCCEntry(scope: "user", service: "kTCCServiceAccessibility", client: "com.example.Orphan", clientType: 0, authValue: 2, classification: "orphan", reason: "bundle_missing", resetSupported: true),
                ],
                counts: ["active": 1, "orphan": 1],
                readOnly: true
            ))
        }
        let orphansProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccOrphans, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: 5_000)
        ) { _, _ in
            .tccInspect(TCCInspectResult(
                fdaGranted: true,
                databasesRead: ["user"],
                skippedDatabases: [],
                totalEntries: 1,
                entries: [
                    TCCEntry(scope: "user", service: "kTCCServiceAccessibility", client: "com.example.Orphan", clientType: 0, authValue: 2, classification: "orphan", reason: "bundle_missing", resetSupported: true),
                ],
                counts: ["orphan": 1],
                readOnly: true
            ))
        }
        let resetProvider = MCPStubGenericProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccReset, requiredService: nil, readOnly: false, maxDeadlineMs: 5_000)
        ) { req, _ in
            XCTAssertNil(req.params?["totp"])
            return .tccReset(TCCResetResult(
                service: req.params?["service"] ?? "",
                bundleId: req.params?["bundleId"] ?? "",
                reset: true,
                method: "tccutil",
                exitCode: 0
            ))
        }

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: .empty,
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [inspectProvider, orphansProvider, resetProvider]),
            sessionProvider: StaticSessionStateProvider(.guiAbsent),
            totpStore: seedStore,
            totpVerifier: verifier,
            leaseStore: leaseStore
        )
        try runtime.start()
        defer { runtime.stop() }

        let mcpBinary = try locateBinary(named: "janus-mcp")

        // 1. Online tools/list + local MCP validation before TOTP enrollment
        let enrolled = try runtime.enrollTOTP()
        let secret = try TOTPEngine.base32Decode(enrolled.secretBase32)
        let badTOTP = "000000"
        let validTOTP1 = TOTPEngine.code(secret: secret, forDate: clock.now())
        let badCandidate = (badTOTP == validTOTP1) ? "111111" : badTOTP

        let preLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"elevation.grant","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"elevation.grant","arguments":{"totp":""}}}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"elevation.grant","arguments":{"totp":true}}}"#,
                #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"tcc.reset","arguments":{"service":"kTCCServiceAccessibility"}}}"#,
                #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"tcc.reset","arguments":{"service":"kTCCServiceAccessibility","bundleId":"com.example.Orphan","leaseId":"lease-1","totp":"123456"}}}"#,
                "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"elevation.grant\",\"arguments\":{\"totp\":\"\(badCandidate)\"}}}",
                "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"elevation.grant\",\"arguments\":{\"scope\":\"tcc.reset\",\"durationSeconds\":180,\"totp\":\"\(validTOTP1)\"}}}",
                #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"elevation.status","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"tcc.inspect","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"tcc.orphans","arguments":{}}}"#,
            ]
        )
        XCTAssertEqual(preLines.count, 11)

        // Check online tools/list includes all 6 host-scoped tools with hostOnline: true and no target requirement
        let listTools = ((preLines[0]["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        let listByName = Dictionary(uniqueKeysWithValues: listTools.compactMap { tool -> (String, [String: Any])? in
            guard let name = tool["name"] as? String else { return nil }
            return (name, tool)
        })
        for op in ["tcc.inspect", "tcc.orphans", "tcc.reset", "elevation.grant", "elevation.status", "elevation.revoke"] {
            XCTAssertNotNil(listByName[op], "Missing \(op) in tools/list")
            let schema = listByName[op]?["inputSchema"] as? [String: Any]
            let req = (schema?["required"] as? [String]) ?? []
            XCTAssertFalse(req.contains("target"))
        }

        // Validation errors return -32602 and never echo TOTP values
        for idx in 1...5 {
            XCTAssertEqual((preLines[idx]["error"] as? [String: Any])?["code"] as? Int, -32602)
            let rawErrText = String(data: try JSONSerialization.data(withJSONObject: preLines[idx]), encoding: .utf8) ?? ""
            XCTAssertFalse(rawErrText.contains("123456"))
        }

        // Bad TOTP -> POLICY_DENIED and zero echo of badCandidate
        let badGrantRes = preLines[6]["result"] as? [String: Any]
        XCTAssertEqual(badGrantRes?["isError"] as? Bool, true)
        let badGrantStr = String(data: try JSONSerialization.data(withJSONObject: preLines[6]), encoding: .utf8) ?? ""
        XCTAssertFalse(badGrantStr.contains(badCandidate))

        // Valid TOTP -> granted lease
        let grantRes = preLines[7]["result"] as? [String: Any]
        XCTAssertEqual(grantRes?["isError"] as? Bool, false)
        let grantStruct = grantRes?["structuredContent"] as? [String: Any]
        let grantPayloadVal = (grantStruct?["payload"] as? [String: Any])?["value"] as? [String: Any]
        let leaseObj = grantPayloadVal?["lease"] as? [String: Any]
        let leaseId = try XCTUnwrap(leaseObj?["leaseId"] as? String)
        let grantStr = String(data: try JSONSerialization.data(withJSONObject: preLines[7]), encoding: .utf8) ?? ""
        XCTAssertFalse(grantStr.contains(validTOTP1))

        // elevation.status, tcc.inspect, tcc.orphans succeed
        let statusVal = (((preLines[8]["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["payload"] as? [String: Any])?["value"] as? [String: Any]
        XCTAssertEqual(statusVal?["totpEnrolled"] as? Bool, true)
        XCTAssertEqual((statusVal?["activeLeases"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((preLines[9]["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertEqual((preLines[10]["result"] as? [String: Any])?["isError"] as? Bool, false)

        // 2. Reject empty/whitespace leaseId/lease on elevation.revoke without revoking active leases
        let badRevokeLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"elevation.revoke","arguments":{"leaseId":""}}}"#,
                #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"elevation.revoke","arguments":{"leaseId":"   "}}}"#,
                #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"elevation.revoke","arguments":{"lease":""}}}"#,
                #"{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"elevation.revoke","arguments":{"lease":"   "}}}"#,
            ]
        )
        XCTAssertEqual(badRevokeLines.count, 4)
        for idx in 0...3 {
            let errObj = badRevokeLines[idx]["error"] as? [String: Any]
            XCTAssertEqual(errObj?["code"] as? Int, -32602)
            XCTAssertTrue(((errObj?["message"] as? String) ?? "").contains("invalid_lease_id"))
        }
        XCTAssertEqual(leaseStore.activeCount(), 1)

        // 3. tcc.reset with leaseId, elevation.revoke, and verify revoked lease fails closed
        let postLines = try runMCPSession(
            binaryURL: mcpBinary,
            socketPath: socketPath,
            requests: [
                "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"tools/call\",\"params\":{\"name\":\"tcc.reset\",\"arguments\":{\"service\":\"kTCCServiceAccessibility\",\"bundleId\":\"com.example.Orphan\",\"leaseId\":\"\(leaseId)\"}}}",
                "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"tools/call\",\"params\":{\"name\":\"elevation.revoke\",\"arguments\":{\"leaseId\":\"\(leaseId)\"}}}",
                "{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"tools/call\",\"params\":{\"name\":\"tcc.reset\",\"arguments\":{\"service\":\"kTCCServiceAccessibility\",\"bundleId\":\"com.example.Orphan\",\"leaseId\":\"\(leaseId)\"}}}",
            ]
        )
        XCTAssertEqual(postLines.count, 3)

        let resetRes = postLines[0]["result"] as? [String: Any]
        XCTAssertEqual(resetRes?["isError"] as? Bool, false)
        let resetVal = ((resetRes?["structuredContent"] as? [String: Any])?["payload"] as? [String: Any])?["value"] as? [String: Any]
        XCTAssertEqual(resetVal?["usedLeaseId"] as? String, leaseId)
        XCTAssertEqual(resetVal?["reset"] as? Bool, true)

        let revokeVal = (((postLines[1]["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["payload"] as? [String: Any])?["value"] as? [String: Any]
        XCTAssertEqual(revokeVal?["revokedCount"] as? Int, 1)
        XCTAssertEqual(revokeVal?["activeLeaseCount"] as? Int, 0)

        let afterRevokeRes = postLines[2]["result"] as? [String: Any]
        XCTAssertEqual(afterRevokeRes?["isError"] as? Bool, true)

        // Audit log must never contain TOTP secrets or codes
        let auditText = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertFalse(auditText.contains(validTOTP1))
        XCTAssertFalse(auditText.contains(badCandidate))
        XCTAssertFalse(auditText.contains(enrolled.secretBase32))
    }

    func testCLITCCAndElevateSubcommandsDoctorAndHelp() throws {
        let cliBinary = try locateBinary(named: "janus")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("jcli2-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(dir.path, 0o700)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Help outputs include new subcommands and flags
        let topHelp = try runCLI(binaryURL: cliBinary, arguments: ["--help"])
        XCTAssertEqual(topHelp.status, 0)
        XCTAssertTrue(topHelp.stdout.contains("tcc"))
        XCTAssertTrue(topHelp.stdout.contains("elevate"))

        for helpArgs in [
            ["tcc", "--help"],
            ["tcc", "inspect", "--help"],
            ["tcc", "orphans", "-h"],
            ["tcc", "reset", "--help"],
            ["elevate", "--help"],
            ["elevate", "grant", "--help"],
            ["elevate", "status", "-h"],
            ["elevate", "revoke", "--help"],
        ] {
            let res = try runCLI(binaryURL: cliBinary, arguments: helpArgs)
            XCTAssertEqual(res.status, 0, "Expected exit 0 for \(helpArgs)")
            XCTAssertTrue(res.stdout.contains("Usage:"), "Missing Usage for \(helpArgs)")
        }

        // 2. Reject bare --totp / --totp= flag without echoing the secret code
        let secretLeakProbe = "998877"
        for badArgs in [
            ["tcc", "reset", "--service", "kTCCServiceAccessibility", "--bundle-id", "com.example.App", "--totp", secretLeakProbe],
            ["elevate", "grant", "--totp", secretLeakProbe],
            ["elevate", "grant", "--totp=\(secretLeakProbe)"],
            ["tcc", "inspect", "--totp", secretLeakProbe],
            ["call", "tcc.reset", "--service", "kTCCServiceAccessibility", "--bundle-id", "com.example.App", "--totp", secretLeakProbe],
        ] {
            let res = try runCLI(binaryURL: cliBinary, arguments: badArgs)
            XCTAssertEqual(res.status, JanusErrorCode.invalidRequest.cliExitCode, "Expected exit 2 for \(badArgs)")
            XCTAssertFalse(res.stdout.contains(secretLeakProbe), "Bare TOTP value leaked to stdout!")
            XCTAssertFalse(res.stderr.contains(secretLeakProbe), "Bare TOTP value leaked to stderr!")
            let json = try parseJSONObject(res.stdout)
            XCTAssertEqual(json["ok"] as? Bool, false)
            XCTAssertEqual((json["error"] as? [String: Any])?["detailCode"] as? String, "bare_totp_flag_forbidden")
            let msg = (json["message"] as? String) ?? ""
            XCTAssertTrue(msg.contains("--totp-env"))
        }

        // 3. Reject missing --totp-env, invalid --duration, conflicting --lease + --totp-env
        let missingEnvRes = try runCLI(binaryURL: cliBinary, arguments: ["elevate", "grant"])
        XCTAssertEqual(missingEnvRes.status, JanusErrorCode.invalidRequest.cliExitCode)
        XCTAssertEqual((try parseJSONObject(missingEnvRes.stdout)["error"] as? [String: Any])?["detailCode"] as? String, "missing_totp_env")

        let emptyEnvRes = try runCLI(binaryURL: cliBinary, arguments: ["elevate", "grant", "--totp-env", "JANUS_UNSET_TOTP_VAR"])
        XCTAssertEqual(emptyEnvRes.status, JanusErrorCode.invalidRequest.cliExitCode)
        XCTAssertEqual((try parseJSONObject(emptyEnvRes.stdout)["error"] as? [String: Any])?["detailCode"] as? String, "missing_totp_env")

        let badDurRes = try runCLI(
            binaryURL: cliBinary,
            arguments: ["elevate", "grant", "--duration", "30", "--totp-env", "JANUS_CLI_TOTP"],
            environment: ["JANUS_CLI_TOTP": "123456"]
        )
        XCTAssertEqual(badDurRes.status, JanusErrorCode.invalidRequest.cliExitCode)
        XCTAssertEqual((try parseJSONObject(badDurRes.stdout)["error"] as? [String: Any])?["detailCode"] as? String, "invalid_elevation_duration")

        let conflictRes = try runCLI(
            binaryURL: cliBinary,
            arguments: ["tcc", "reset", "--service", "kTCCServiceAccessibility", "--bundle-id", "com.example.App", "--lease", "lease-1", "--totp-env", "JANUS_CLI_TOTP"],
            environment: ["JANUS_CLI_TOTP": "123456"]
        )
        XCTAssertEqual(conflictRes.status, JanusErrorCode.invalidRequest.cliExitCode)
        XCTAssertEqual((try parseJSONObject(conflictRes.stdout)["error"] as? [String: Any])?["detailCode"] as? String, "conflicting_step_up_flags")

        // 4. Live runtime CLI parity: doctor, tcc inspect/orphans/reset, elevate grant/status/revoke
        let allowlistPath = dir.appendingPathComponent("allowlist.json").path
        XCTAssertEqual(try runCLI(binaryURL: cliBinary, arguments: ["allowlist", "init", "--path", allowlistPath]).status, 0)

        let socketPath = dir.appendingPathComponent("cli2.sock").path
        let auditPath = dir.appendingPathComponent("audit.log").path

        final class CLIClockBox: @unchecked Sendable {
            private let lock = NSLock()
            var date = Date(timeIntervalSince1970: 1_700_000_000)
            func now() -> Date { lock.withLock { date } }
            func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
        }
        let clock = CLIClockBox()
        let seedStore = InMemoryTOTPSeedStore()
        let verifier = TOTPVerifier(clock: { clock.now() })
        let leaseStore = ElevationLeaseStore(clock: { clock.now() })

        final class FDAFlag: @unchecked Sendable {
            private let lock = NSLock()
            var state: TCCState = .required
            func get() -> TCCState { lock.withLock { state } }
            func set(_ s: TCCState) { lock.withLock { state = s } }
        }
        let fdaFlag = FDAFlag()

        final class CLIStubTCCProvider: CapabilityProvider {
            let descriptor: CapabilityDescriptor
            let fdaFlag: FDAFlag
            let handler: @Sendable (JanusRequest) -> JanusPayload
            var requiresAquaSession: Bool { false }
            init(descriptor: CapabilityDescriptor, fdaFlag: FDAFlag, handler: @escaping @Sendable (JanusRequest) -> JanusPayload) {
                self.descriptor = descriptor
                self.fdaFlag = fdaFlag
                self.handler = handler
            }
            func preflight() -> CapabilityPreflight {
                if descriptor.requiredService == "FullDiskAccess" {
                    return CapabilityPreflight(state: fdaFlag.get(), service: "FullDiskAccess")
                }
                return .granted
            }
            func execute(request: JanusRequest, target: AllowlistTarget, deadline: DispatchTime) throws -> CapabilityExecutionResult {
                CapabilityExecutionResult(payload: handler(request))
            }
        }

        let inspectP = CLIStubTCCProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccInspect, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: 5_000),
            fdaFlag: fdaFlag
        ) { _ in
            .tccInspect(TCCInspectResult(fdaGranted: true, databasesRead: ["user"], totalEntries: 1, entries: [], counts: ["active": 1]))
        }
        let orphansP = CLIStubTCCProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccOrphans, requiredService: "FullDiskAccess", readOnly: true, maxDeadlineMs: 5_000),
            fdaFlag: fdaFlag
        ) { _ in
            .tccInspect(TCCInspectResult(fdaGranted: true, databasesRead: ["user"], totalEntries: 0, entries: [], counts: [:]))
        }
        let resetP = CLIStubTCCProvider(
            descriptor: CapabilityDescriptor(name: JanusOperation.tccReset, requiredService: nil, readOnly: false, maxDeadlineMs: 5_000),
            fdaFlag: fdaFlag
        ) { req in
            .tccReset(TCCResetResult(
                service: req.params?["service"] ?? "",
                bundleId: req.params?["bundleId"] ?? "",
                reset: true,
                method: "tccutil",
                exitCode: 0
            ))
        }

        let runtime = JanusHostRuntime(
            socketPath: socketPath,
            allowlist: try AllowlistLoader.load(from: allowlistPath),
            auditLog: try AuditLog(path: auditPath),
            authenticator: MCPTestAuth(),
            registry: CapabilityRegistry(providers: [inspectP, orphansP, resetP]),
            sessionProvider: StaticSessionStateProvider(.guiAbsent),
            totpStore: seedStore,
            totpVerifier: verifier,
            leaseStore: leaseStore
        )
        try runtime.start()
        defer { runtime.stop() }

        // Doctor before enrollment & FDA required -> still ok:true, reports totpEnrolled:false, fdaHint
        let doc1 = try runCLI(binaryURL: cliBinary, arguments: ["doctor", "--socket", socketPath, "--allowlist", allowlistPath, "--json"])
        XCTAssertEqual(doc1.status, 0, doc1.stdout)
        let doc1JSON = try parseJSONObject(doc1.stdout)
        XCTAssertEqual(doc1JSON["totpEnrolled"] as? Bool, false)
        XCTAssertEqual(doc1JSON["activeElevationLeases"] as? Int, 0)
        XCTAssertEqual(doc1JSON["fullDiskAccess"] as? String, "required")
        XCTAssertTrue(((doc1JSON["fdaHint"] as? String) ?? "").contains("Full Disk Access"))

        // Enroll TOTP and grant lease via CLI --totp-env
        let enrolled = try runtime.enrollTOTP()
        let secret = try TOTPEngine.base32Decode(enrolled.secretBase32)
        let totp1 = TOTPEngine.code(secret: secret, forDate: clock.now())

        let grantCLI = try runCLI(
            binaryURL: cliBinary,
            arguments: ["elevate", "grant", "--socket", socketPath, "--scope", "tcc.reset", "--duration", "120", "--totp-env", "JANUS_CLI_TOTP", "--json"],
            environment: ["JANUS_CLI_TOTP": totp1]
        )
        XCTAssertEqual(grantCLI.status, 0, grantCLI.stdout)
        let grantCLIJSON = try parseJSONObject(grantCLI.stdout)
        let leaseId = try XCTUnwrap((((grantCLIJSON["payload"] as? [String: Any])?["value"] as? [String: Any])?["lease"] as? [String: Any])?["leaseId"] as? String)

        // Elevate status
        let statusCLI = try runCLI(binaryURL: cliBinary, arguments: ["elevate", "status", "--socket", socketPath, "--json"])
        XCTAssertEqual(statusCLI.status, 0)
        let statusVal = ((try parseJSONObject(statusCLI.stdout)["payload"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual(statusVal?["totpEnrolled"] as? Bool, true)
        XCTAssertEqual((statusVal?["activeLeases"] as? [[String: Any]])?.count, 1)

        // Grant FDA and run doctor + tcc inspect + tcc orphans
        fdaFlag.set(.granted)
        let doc2 = try runCLI(binaryURL: cliBinary, arguments: ["doctor", "--socket", socketPath, "--allowlist", allowlistPath])
        XCTAssertEqual(doc2.status, 0)
        let doc2JSON = try parseJSONObject(doc2.stdout)
        XCTAssertEqual(doc2JSON["totpEnrolled"] as? Bool, true)
        XCTAssertEqual(doc2JSON["activeElevationLeases"] as? Int, 1)
        XCTAssertEqual(doc2JSON["fullDiskAccess"] as? String, "granted")
        let doc2Elevation = try XCTUnwrap(doc2JSON["elevationStatus"] as? [String: Any])
        let doc2ActiveLeases = try XCTUnwrap(doc2Elevation["activeLeases"] as? [[String: Any]])
        XCTAssertTrue(doc2ActiveLeases.contains { ($0["leaseId"] as? String) == leaseId })

        // Empty/whitespace --lease rejected before dispatch on call & elevate revoke
        for badLeaseArgs in [
            ["call", "elevation.revoke", "--socket", socketPath, "--lease", ""],
            ["call", "elevation.revoke", "--socket", socketPath, "--lease", "   "],
            ["elevate", "revoke", "--socket", socketPath, "--lease", ""],
            ["elevate", "revoke", "--socket", socketPath, "--lease", "   "],
        ] {
            let badLeaseRes = try runCLI(binaryURL: cliBinary, arguments: badLeaseArgs)
            XCTAssertEqual(badLeaseRes.status, JanusErrorCode.invalidRequest.cliExitCode, "Expected exit 2 for \(badLeaseArgs)")
            XCTAssertEqual((try parseJSONObject(badLeaseRes.stdout)["error"] as? [String: Any])?["detailCode"] as? String, "invalid_lease_id")
        }
        XCTAssertEqual(leaseStore.activeCount(), 1)

        let inspectCLI = try runCLI(binaryURL: cliBinary, arguments: ["tcc", "inspect", "--socket", socketPath, "--json"])
        XCTAssertEqual(inspectCLI.status, 0)
        XCTAssertEqual(try parseJSONObject(inspectCLI.stdout)["ok"] as? Bool, true)

        let orphansCLI = try runCLI(binaryURL: cliBinary, arguments: ["tcc", "orphans", "--socket", socketPath, "--json"])
        XCTAssertEqual(orphansCLI.status, 0)
        XCTAssertEqual(try parseJSONObject(orphansCLI.stdout)["ok"] as? Bool, true)

        // tcc reset via --lease
        let resetLeaseCLI = try runCLI(binaryURL: cliBinary, arguments: [
            "tcc", "reset", "--socket", socketPath, "--service", "kTCCServiceAccessibility", "--bundle-id", "com.example.Orphan", "--lease", leaseId, "--json",
        ])
        XCTAssertEqual(resetLeaseCLI.status, 0, resetLeaseCLI.stdout)
        let resetLeaseVal = ((try parseJSONObject(resetLeaseCLI.stdout)["payload"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual(resetLeaseVal?["usedLeaseId"] as? String, leaseId)
        XCTAssertEqual(resetLeaseVal?["reset"] as? Bool, true)

        // elevate revoke --lease <id>
        let revokeCLI = try runCLI(binaryURL: cliBinary, arguments: ["elevate", "revoke", "--socket", socketPath, "--lease", leaseId, "--json"])
        XCTAssertEqual(revokeCLI.status, 0)
        let revokeVal = ((try parseJSONObject(revokeCLI.stdout)["payload"] as? [String: Any])?["value"] as? [String: Any])
        XCTAssertEqual(revokeVal?["revokedCount"] as? Int, 1)
        XCTAssertEqual(revokeVal?["activeLeaseCount"] as? Int, 0)

        // tcc reset directly via --totp-env (new 30s time step)
        clock.advance(30)
        let totp2 = TOTPEngine.code(secret: secret, forDate: clock.now())
        let resetTOTPCLI = try runCLI(
            binaryURL: cliBinary,
            arguments: [
                "tcc", "reset", "--socket", socketPath, "--service", "kTCCServiceAccessibility", "--bundle-id", "com.example.Orphan", "--totp-env", "JANUS_CLI_TOTP2", "--json",
            ],
            environment: ["JANUS_CLI_TOTP2": totp2]
        )
        XCTAssertEqual(resetTOTPCLI.status, 0, resetTOTPCLI.stdout)
        XCTAssertEqual(try parseJSONObject(resetTOTPCLI.stdout)["ok"] as? Bool, true)

        // Audit log must never contain raw TOTP codes or secret
        let auditText = try String(contentsOfFile: auditPath, encoding: .utf8)
        XCTAssertFalse(auditText.contains(totp1))
        XCTAssertFalse(auditText.contains(totp2))
        XCTAssertFalse(auditText.contains(enrolled.secretBase32))
    }

    private func locateBinary(named name: String) throws -> URL {
        // SwiftPM places built executables alongside the `.xctest` bundle.
        let bundleURL = Bundle(for: type(of: self)).bundleURL
        let sibling = bundleURL.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debugBin = repoRoot.appendingPathComponent(".build/debug/\(name)")
        if FileManager.default.isExecutableFile(atPath: debugBin.path) {
            return debugBin
        }
        throw NSError(domain: "JanusMCPTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name) binary not found"])
    }

    private func runCLI(
        binaryURL: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in environment {
                merged[k] = v
            }
            proc.environment = merged
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        try proc.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    private func parseJSONObject(_ raw: String) throws -> [String: Any] {
        guard let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "JanusMCPTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON: \(raw)"])
        }
        return obj
    }

    private func runMCPSession(
        binaryURL: URL,
        socketPath: String,
        extraArgs: [String] = [],
        environment: [String: String]? = nil,
        requests: [String]
    ) throws -> [[String: Any]] {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = ["--socket", socketPath] + extraArgs
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (k, v) in environment {
                merged[k] = v
            }
            proc.environment = merged
        }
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
